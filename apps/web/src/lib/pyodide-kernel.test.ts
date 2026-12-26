import { KernelMessage, type Contents } from '@jupyterlab/services';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import {
  buildPackagePolicyScript,
  canInterruptInPlace,
  createPyodideKernel,
  GanymedePyodideKernel,
  PYODIDE_KERNEL_SPEC,
  PYODIDE_SIGINT,
  resolvePyodideAssets,
} from './pyodide-kernel';
import {
  PYODIDE_INSTALL_PACKAGES_LABEL,
  resetPyodideSettingsFallback,
  savePyodideSettings,
} from './pyodide-settings';
import { UNISOLATED_INTERRUPT_REASON } from './state-reset';

interface ComlinkApplyMsg {
  id?: string;
  type?: string;
  path?: string[];
  argumentList?: Array<{ type?: string; value?: unknown }>;
}

function findComlinkCall(posted: unknown[], method: string): ComlinkApplyMsg | undefined {
  return posted.find(
    msg =>
      typeof msg === 'object' &&
      msg !== null &&
      (msg as ComlinkApplyMsg).type === 'APPLY' &&
      (msg as ComlinkApplyMsg).path?.[0] === method,
  ) as ComlinkApplyMsg | undefined;
}

/** Whether a worker `execute` call is `#1036`'s internal package-policy snippet. */
function isPackagePolicyCall(parent: unknown): boolean {
  return (
    typeof parent === 'object' &&
    parent !== null &&
    (parent as { header?: { msg_id?: string } }).header?.msg_id === 'ganymede-package-policy'
  );
}

/** Decodes a coincident RPC postMessage envelope `{ [channel]: [id, sb, action?, args?] }`. */
function parseCoincidentPost(data: unknown): {
  channel: string;
  id: number;
  sb: Int32Array;
  action?: string;
  args?: unknown[];
} | null {
  if (typeof data !== 'object' || data === null) return null;
  const entries = Object.entries(data as Record<string, unknown>);
  if (entries.length !== 1 || !Array.isArray(entries[0]![1])) return null;
  const [channel, payload] = entries[0]!;
  const [id, sb, action, args] = payload as [number, Int32Array, string?, unknown[]?];
  if (typeof id !== 'number' || !(sb instanceof Int32Array)) return null;
  return { channel, id, sb, action, args };
}

/** Replies to a coincident RPC transaction on its SharedArrayBuffer. */
function replyCoincident(
  sb: Int32Array,
  pendingResults: Map<number, string>,
  id: number,
  result?: unknown,
): void {
  if (result !== undefined) {
    const encoded = JSON.stringify(result);
    pendingResults.set(id, encoded);
    Atomics.store(sb, 1, encoded.length);
  }
  Atomics.store(sb, 0, 1);
  Atomics.notify(sb, 0);
}

/** Completes coincident phase-2 payload transfer (tail-first + atomic publish). */
function writeCoincidentPhase2(sb: Int32Array, payload: string): void {
  const view = new Uint16Array(sb.buffer);
  for (let i = 2; i < payload.length; i++) view[i] = payload.charCodeAt(i);
  const head = new Uint16Array(2);
  if (payload.length > 0) head[0] = payload.charCodeAt(0);
  if (payload.length > 1) head[1] = payload.charCodeAt(1);
  Atomics.store(sb, 0, new Int32Array(head.buffer)[0]!);
  Atomics.notify(sb, 0);
}

describe('pyodide-kernel', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
    vi.unstubAllGlobals();
    localStorage.clear();
    resetPyodideSettingsFallback();
  });

  it('registers the python kernelspec with display name "Python (Pyodide)"', () => {
    expect(PYODIDE_KERNEL_SPEC).toEqual({
      name: 'python',
      display_name: 'Python (Pyodide)',
      language: 'python',
      argv: [],
      resources: {},
    });
  });

  it('resolves asset URLs against root, subpath, and relative bases', () => {
    const fromRoot = resolvePyodideAssets('http://127.0.0.1:4173/?open=demo.ipynb', {
      pyodideUrl: '/pyodide/pyodide-314.0.6/pyodide.mjs',
      lockFileUrl: '/pyodide/pyodide-314.0.6/pyodide-lock.json?v=12345678',
      pipliteWheelUrl: '/pyodide/pypi-0.8.7/piplite-0.8.7-py3-none-any.whl',
      pipliteAllJsonUrl: '/pyodide/pypi-0.8.7/all.json?v=87654321',
      pyodideCdnAllJsonUrl: '/pyodide/pyodide-314.0.6/cdn/all.json?v=abcdef12',
    });
    expect(fromRoot).toEqual({
      pyodideUrl: 'http://127.0.0.1:4173/pyodide/pyodide-314.0.6/pyodide.mjs',
      lockFileUrl: 'http://127.0.0.1:4173/pyodide/pyodide-314.0.6/pyodide-lock.json?v=12345678',
      pipliteWheelUrl: 'http://127.0.0.1:4173/pyodide/pypi-0.8.7/piplite-0.8.7-py3-none-any.whl',
      pipliteAllJsonUrl: 'http://127.0.0.1:4173/pyodide/pypi-0.8.7/all.json?v=87654321',
      pyodideCdnAllJsonUrl: 'http://127.0.0.1:4173/pyodide/pyodide-314.0.6/cdn/all.json?v=abcdef12',
    });

    const fromSubpath = resolvePyodideAssets('https://example.com/ganymede/index.html', {
      pyodideUrl: './pyodide/pyodide-314.0.6/pyodide.mjs',
      lockFileUrl: './pyodide/pyodide-314.0.6/pyodide-lock.json?v=12345678',
      pipliteWheelUrl: './pyodide/pypi-0.8.7/piplite-0.8.7-py3-none-any.whl',
      pipliteAllJsonUrl: './pyodide/pypi-0.8.7/all.json?v=87654321',
      pyodideCdnAllJsonUrl: './pyodide/pyodide-314.0.6/cdn/all.json?v=abcdef12',
    });
    expect(fromSubpath.pyodideUrl).toBe(
      'https://example.com/ganymede/pyodide/pyodide-314.0.6/pyodide.mjs',
    );
    expect(fromSubpath.pipliteAllJsonUrl).toBe(
      'https://example.com/ganymede/pyodide/pypi-0.8.7/all.json?v=87654321',
    );
    expect(fromSubpath.pyodideCdnAllJsonUrl).toBe(
      'https://example.com/ganymede/pyodide/pyodide-314.0.6/cdn/all.json?v=abcdef12',
    );
  });

  it('configures local bundled URLs plus Pyodide CDN index when package installs are enabled (default)', () => {
    const terminated = vi.fn();
    const posted: unknown[] = [];

    class FakeWorker extends EventTarget {
      url: string | URL;
      options: WorkerOptions | undefined;
      constructor(url: string | URL, options?: WorkerOptions) {
        super();
        this.url = url;
        this.options = options;
      }
      postMessage(data: unknown) {
        posted.push(data);
      }
      terminate() {
        terminated();
      }
    }

    vi.stubGlobal('Worker', FakeWorker);
    vi.stubGlobal('crossOriginIsolated', false);

    const kernel = createPyodideKernel({
      id: 'k-py-1',
      name: 'python',
      location: '',
      sendMessage: vi.fn(),
      contentsManager: {} as Contents.IManager,
      browsingContextId: 'ctx-123',
      mountDrive: true,
    });

    expect(canInterruptInPlace()).toBe(false);
    expect(kernel.canInterruptInPlace).toBe(false);
    expect(kernel.interruptBuffer).toBeUndefined();
    expect(kernel.interrupt()).toBe(false);

    const initCall = findComlinkCall(posted, 'initialize');
    expect(initCall).toBeDefined();
    const remoteOpts = initCall!.argumentList?.[0]?.value as {
      pyodideUrl: string;
      indexUrl: string;
      pipliteWheelUrl: string;
      pipliteUrls: string[];
      disablePyPIFallback: boolean;
      browsingContextId: string;
      mountDrive: boolean;
      interruptBuffer?: unknown;
      loadPyodideOptions: { lockFileURL: string; packages: string[] };
    };
    expect(remoteOpts.pyodideUrl).toMatch(/^http:\/\/localhost(?::\d+)?\/pyodide\/pyodide-314\./);
    expect(remoteOpts.pyodideUrl).toMatch(/\/pyodide\.mjs$/);
    expect(remoteOpts.indexUrl).toBe(
      remoteOpts.pyodideUrl.slice(0, remoteOpts.pyodideUrl.lastIndexOf('/') + 1),
    );
    expect(remoteOpts.loadPyodideOptions.lockFileURL).toMatch(
      /\/pyodide-lock\.json\?v=[0-9a-f]{8}$/,
    );
    expect(remoteOpts.pipliteWheelUrl).toMatch(/\/pyodide\/pypi-0\.8\.\d+\/piplite-.*\.whl$/);
    expect(remoteOpts.pipliteUrls).toHaveLength(2);
    expect(remoteOpts.pipliteUrls[0]).toMatch(
      /\/pyodide\/pypi-0\.8\.\d+\/all\.json\?v=[0-9a-f]{8}$/,
    );
    expect(remoteOpts.pipliteUrls[1]).toMatch(
      /\/pyodide\/pyodide-314\.0\.\d+\/cdn\/all\.json\?v=[0-9a-f]{8}$/,
    );
    expect(remoteOpts.disablePyPIFallback).toBe(false);
    expect(remoteOpts.browsingContextId).toBe('ctx-123');
    expect(remoteOpts.mountDrive).toBe(true);
    expect(remoteOpts.interruptBuffer).toBeUndefined();

    // Disposing before Pyodide loads terminates the Worker cleanly.
    kernel.dispose();
    expect(terminated).toHaveBeenCalledTimes(1);
    expect(kernel.isDisposed).toBe(true);
  });

  describe('isolated page without SharedArrayBuffer (#1311)', () => {
    /** An isolated page whose `SharedArrayBuffer` is gone: the kernel must use Comlink. */
    function startKernelWithoutSab(
      extra: { logger?: ReturnType<typeof vi.fn>; failInitialize?: string } = {},
    ) {
      const posted: unknown[] = [];
      const workers: FakeWorker[] = [];

      class FakeWorker extends EventTarget {
        url: string | URL;
        constructor(url: string | URL) {
          super();
          this.url = url;
          workers.push(this);
        }
        postMessage(data: unknown) {
          posted.push(data);
          const msg = data as ComlinkApplyMsg;
          if (
            extra.failInitialize !== undefined &&
            msg.type === 'APPLY' &&
            msg.id &&
            msg.path?.[0] === 'initialize'
          ) {
            // Comlink's wire format for a value the worker threw.
            queueMicrotask(() =>
              this.dispatchEvent(
                new MessageEvent('message', {
                  data: {
                    id: msg.id,
                    type: 'HANDLER',
                    name: 'throw',
                    value: {
                      isError: true,
                      value: { message: extra.failInitialize, name: 'Error' },
                    },
                  },
                }),
              ),
            );
          }
        }
        terminate() {}
      }

      vi.stubGlobal('Worker', FakeWorker);
      vi.stubGlobal('crossOriginIsolated', true);
      vi.stubGlobal('SharedArrayBuffer', undefined);

      const sendMessage = vi.fn();
      const kernel = createPyodideKernel({
        id: 'k-py-no-sab',
        name: 'python',
        location: '',
        sendMessage,
        contentsManager: {} as Contents.IManager,
        mountDrive: false,
        // The library reads `options.logger` but its option type omits it.
        ...({ logger: extra.logger } as object),
      });
      return { kernel, posted, workers, sendMessage };
    }

    it('starts the Comlink worker and talks Comlink to it, not coincident', () => {
      const { kernel, posted, workers } = startKernelWithoutSab();
      try {
        expect(canInterruptInPlace()).toBe(false);
        expect(kernel.canInterruptInPlace).toBe(false);
        expect(kernel.interruptBuffer).toBeUndefined();
        expect(workers).toHaveLength(1);
        expect(String(workers[0]!.url)).toMatch(/pyodide-comlink/);
        expect(String(workers[0]!.url)).not.toMatch(/pyodide-coincident/);

        expect(findComlinkCall(posted, 'initialize')).toBeDefined();
        expect(posted.every(msg => parseCoincidentPost(msg) === null)).toBe(true);
      } finally {
        kernel.dispose();
      }
    });

    it('rejects ready and logs a critical entry when initialize throws', async () => {
      const logger = vi.fn();
      const { kernel } = startKernelWithoutSab({ logger, failInitialize: 'boom 1311' });
      try {
        await expect(kernel.ready).rejects.toBe('boom 1311');
        expect(logger).toHaveBeenCalledWith({
          payload: { type: 'text', level: 'critical', data: 'boom 1311' },
          kernelId: 'k-py-no-sab',
        });
      } finally {
        kernel.dispose();
      }
    });

    it("forwards the worker's log messages to the logger", () => {
      const logger = vi.fn();
      const { kernel, workers } = startKernelWithoutSab({ logger });
      try {
        const payload = { type: 'text', level: 'info', data: 'loading pyodide' };
        workers[0]!.dispatchEvent(new MessageEvent('message', { data: { _logMessage: payload } }));
        expect(logger).toHaveBeenCalledWith({ payload, kernelId: 'k-py-no-sab' });
      } finally {
        kernel.dispose();
      }
    });

    it("delivers the worker's kernel messages to the kernel", () => {
      const { kernel, workers, sendMessage } = startKernelWithoutSab();
      try {
        workers[0]!.dispatchEvent(
          new MessageEvent('message', {
            data: {
              _kernelMessage: {
                type: 'stream',
                bundle: { name: 'stdout', text: 'NO_SAB 42\n' },
                parentHeader: { msg_id: 'parent-1' },
              },
            },
          }),
        );
        expect(sendMessage).toHaveBeenCalledTimes(1);
        const sent = sendMessage.mock.calls[0]![0] as {
          header: { msg_type: string };
          content: { name: string; text: string };
        };
        expect(sent.header.msg_type).toBe('stream');
        expect(sent.content).toEqual({ name: 'stdout', text: 'NO_SAB 42\n' });
      } finally {
        kernel.dispose();
      }
    });
  });

  it('ignores a caller-supplied interruptBuffer when not cross-origin isolated (#295)', () => {
    const posted: unknown[] = [];

    class FakeWorker extends EventTarget {
      postMessage(data: unknown) {
        posted.push(data);
      }
      terminate() {}
    }

    vi.stubGlobal('Worker', FakeWorker);
    vi.stubGlobal('crossOriginIsolated', false);

    const resolved = resolvePyodideAssets();
    const kernel = new GanymedePyodideKernel({
      id: 'k-py-noniso-buf',
      name: 'python',
      location: '',
      sendMessage: vi.fn(),
      contentsManager: {} as Contents.IManager,
      mountDrive: false,
      pyodideUrl: resolved.pyodideUrl,
      pipliteWheelUrl: resolved.pipliteWheelUrl,
      pipliteUrls: [resolved.pipliteAllJsonUrl],
      disablePyPIFallback: true,
      loadPyodideOptions: { lockFileURL: resolved.lockFileUrl, packages: [] },
      interruptBuffer: new Int32Array(new SharedArrayBuffer(4)),
    });

    expect(kernel.canInterruptInPlace).toBe(false);
    expect(kernel.interruptBuffer).toBeUndefined();
    expect(kernel.interrupt()).toBe(false);

    const initCall = findComlinkCall(posted, 'initialize');
    const remoteOpts = initCall?.argumentList?.[0]?.value as { interruptBuffer?: unknown };
    expect(remoteOpts?.interruptBuffer).toBeUndefined();

    kernel.dispose();
  });

  it('sets disablePyPIFallback and omits the CDN index when package installs are disabled', () => {
    const posted: unknown[] = [];

    class FakeWorker extends EventTarget {
      postMessage(data: unknown) {
        posted.push(data);
      }
      terminate() {}
    }

    vi.stubGlobal('Worker', FakeWorker);
    vi.stubGlobal('crossOriginIsolated', false);

    const kernel = createPyodideKernel({
      id: 'k-py-off',
      name: 'python',
      location: '',
      sendMessage: vi.fn(),
      contentsManager: {} as Contents.IManager,
      mountDrive: false,
      allowPackageInstalls: false,
    });

    const initCall = findComlinkCall(posted, 'initialize');
    expect(initCall).toBeDefined();
    const remoteOpts = initCall!.argumentList?.[0]?.value as {
      pipliteUrls: string[];
      disablePyPIFallback: boolean;
    };
    expect(remoteOpts.disablePyPIFallback).toBe(true);
    expect(remoteOpts.pipliteUrls).toHaveLength(1);
    expect(remoteOpts.pipliteUrls[0]).toMatch(
      /\/pyodide\/pypi-0\.8\.\d+\/all\.json\?v=[0-9a-f]{8}$/,
    );
    expect(remoteOpts.pipliteUrls.some(u => u.includes('/cdn/all.json'))).toBe(false);

    kernel.dispose();
  });

  it('installs the package policy right after initialize resolves and fails closed on non-ok replies', async () => {
    const posted: unknown[] = [];
    let executeReply: Record<string, unknown> | undefined = { status: 'ok', execution_count: 1 };

    class RespondingWorker extends EventTarget {
      postMessage(data: unknown) {
        posted.push(data);
        const msg = data as ComlinkApplyMsg;
        if (msg.type === 'APPLY' && msg.id && msg.path?.[0] === 'initialize') {
          queueMicrotask(() => {
            this.dispatchEvent(
              new MessageEvent('message', {
                data: { id: msg.id, type: 'RAW', value: undefined },
              }),
            );
          });
        } else if (msg.type === 'APPLY' && msg.id && msg.path?.[0] === 'execute') {
          queueMicrotask(() => {
            this.dispatchEvent(
              new MessageEvent('message', {
                data: { id: msg.id, type: 'RAW', value: executeReply },
              }),
            );
          });
        }
      }
      terminate() {}
    }

    vi.stubGlobal('Worker', RespondingWorker);
    vi.stubGlobal('crossOriginIsolated', false);

    const kernel = createPyodideKernel({
      id: 'k-policy-ok',
      name: 'python',
      location: '',
      sendMessage: vi.fn(),
      contentsManager: {} as Contents.IManager,
      mountDrive: false,
      allowPackageInstalls: false,
    });

    await kernel.ready;
    const policyCall = findComlinkCall(posted, 'execute');
    expect(policyCall).toBeDefined();
    const execContent = policyCall!.argumentList?.[0]?.value as {
      code: string;
      silent: boolean;
      store_history: boolean;
    };
    expect(execContent.silent).toBe(true);
    expect(execContent.store_history).toBe(false);
    expect(execContent.code).toContain('allow_internet = False');
    expect(execContent.code).toContain(PYODIDE_INSTALL_PACKAGES_LABEL);
    kernel.dispose();

    // Fail-closed: if the policy hook raises, aborts, or returns an empty reply, kernel.ready rejects.
    const badReplies: Array<Record<string, unknown> | undefined> = [
      { status: 'error', ename: 'RuntimeError', evalue: 'hook failed', traceback: [] },
      { status: 'abort' },
      undefined,
    ];
    for (const badReply of badReplies) {
      posted.length = 0;
      executeReply = badReply;
      const failing = createPyodideKernel({
        id: 'k-policy-err',
        name: 'python',
        location: '',
        sendMessage: vi.fn(),
        contentsManager: {} as Contents.IManager,
        mountDrive: false,
        allowPackageInstalls: false,
      });
      await expect(failing.ready).rejects.toThrow(
        /Failed to configure Python package install policy/,
      );
      failing.dispose();
    }
  });

  it('rejects ready immediately when disposed while package policy setup is in flight', async () => {
    let finishInit: (() => void) | undefined;

    class HangingPolicyWorker extends EventTarget {
      postMessage(data: unknown) {
        const msg = data as ComlinkApplyMsg;
        if (msg.type === 'APPLY' && msg.id && msg.path?.[0] === 'initialize') {
          const id = msg.id;
          finishInit = () =>
            this.dispatchEvent(
              new MessageEvent('message', { data: { id, type: 'RAW', value: undefined } }),
            );
        }
        // Intentionally never replies to `execute`.
      }
      terminate() {}
    }

    vi.stubGlobal('Worker', HangingPolicyWorker);
    vi.stubGlobal('crossOriginIsolated', false);

    const kernel = createPyodideKernel({
      id: 'k-policy-hang',
      name: 'python',
      location: '',
      sendMessage: vi.fn(),
      contentsManager: {} as Contents.IManager,
      mountDrive: false,
      allowPackageInstalls: false,
    });

    finishInit!();
    await new Promise(resolve => setTimeout(resolve, 10));

    kernel.dispose();
    await expect(kernel.ready).rejects.toThrow(/was disposed/);
  });

  it('builds package policy script embedding the setting name, flag, local prefix, and history reset', () => {
    const off = buildPackagePolicyScript(false, 'http://127.0.0.1:4173/my%20app/pyodide/');
    expect(off).toContain('allow_internet = False');
    expect(off).toContain(JSON.stringify(PYODIDE_INSTALL_PACKAGES_LABEL));
    expect(off).toContain('"http://127.0.0.1:4173/my%20app/pyodide/"');
    expect(off).toContain('unquote(base.path)');
    expect(off).toContain('_mp_index.PYPI_URL if u == _mp_index.PYPI else u');
    expect(off).toContain('hm._i00 = hm._i = hm._ii = hm._iii = ""');
    expect(off).toContain('input_hist_raw');
    expect(off).toContain('db_input_cache');

    const on = buildPackagePolicyScript(true, 'http://127.0.0.1:4173/pyodide/');
    expect(on).toContain('allow_internet = True');

    const withDir = buildPackagePolicyScript(true, 'http://127.0.0.1:4173/pyodide/', {
      mountDrive: true,
      initialDirectory: 'Ganymede/quote "dir"',
      params: '{"x":1}',
    });
    expect(withDir).toContain('_target = "/drive/" + "Ganymede/quote \\"dir\\""');
    expect(withDir).toContain('_os.chdir(_target)');
    expect(withDir).toContain('_os.environ["GANYMEDE_PARAMS"] = "{\\"x\\":1}"');
  });

  it('reads Pyodide package-install setting on start and applies changes on kernel restart', async () => {
    const { createLiteParts } = await import('./lite');
    const initOpts: Array<{ disablePyPIFallback: boolean; pipliteUrls: string[] }> = [];

    class RecordingWorker extends EventTarget {
      postMessage(data: unknown) {
        const msg = data as ComlinkApplyMsg;
        if (msg.type === 'APPLY' && msg.path?.[0] === 'initialize') {
          initOpts.push(
            msg.argumentList?.[0]?.value as {
              disablePyPIFallback: boolean;
              pipliteUrls: string[];
            },
          );
        }
      }
      terminate() {}
    }

    vi.stubGlobal('Worker', RecordingWorker);
    vi.stubGlobal('crossOriginIsolated', false);

    const parts = await createLiteParts();
    // Default ON.
    const model = await parts.kernelClient.startNew({ name: 'python', location: '' });
    expect(initOpts).toHaveLength(1);
    expect(initOpts[0]!.disablePyPIFallback).toBe(false);
    expect(initOpts[0]!.pipliteUrls).toHaveLength(2);

    // Toggle OFF and restart kernel: the recreated Worker gets disablePyPIFallback: true & no CDN index.
    savePyodideSettings({ allowPackageInstalls: false });
    await parts.kernelClient.restart(model.id);
    expect(initOpts).toHaveLength(2);
    expect(initOpts[1]!.disablePyPIFallback).toBe(true);
    expect(initOpts[1]!.pipliteUrls).toHaveLength(1);

    parts.dispose();
  });

  it('does not abort startup package-policy setup when interrupt() is called before ready completes (#295)', async () => {
    let finishInit: (() => void) | undefined;
    let finishPolicy: (() => void) | undefined;
    let bufferDuringPolicy: number | undefined;
    let workerBuf: Int32Array | undefined;
    const pendingResults = new Map<number, string>();

    class StartupGatedWorker extends EventTarget {
      postMessage(data: unknown) {
        const call = parseCoincidentPost(data);
        if (!call) return;
        const { id, sb, action, args } = call;
        if (!action) {
          const payload = pendingResults.get(id) ?? '';
          pendingResults.delete(id);
          queueMicrotask(() => writeCoincidentPhase2(sb, payload));
          return;
        }
        if (action === 'initialize') {
          workerBuf = (args?.[0] as { interruptBuffer?: Int32Array } | undefined)?.interruptBuffer;
          finishInit = () => queueMicrotask(() => replyCoincident(sb, pendingResults, id));
          return;
        }
        if (action === 'execute' && isPackagePolicyCall(args?.[1])) {
          bufferDuringPolicy = workerBuf ? Atomics.load(workerBuf, 0) : undefined;
          finishPolicy = () => {
            const seen = workerBuf ? Atomics.load(workerBuf, 0) : undefined;
            const reply =
              seen === PYODIDE_SIGINT
                ? { status: 'error', ename: 'KeyboardInterrupt', evalue: '', traceback: [] }
                : { status: 'ok', execution_count: 1 };
            queueMicrotask(() => replyCoincident(sb, pendingResults, id, reply));
          };
        }
      }
      terminate() {}
    }

    vi.stubGlobal('Worker', StartupGatedWorker);
    vi.stubGlobal('crossOriginIsolated', true);

    const kernel = createPyodideKernel({
      id: 'k-py-startup-race',
      name: 'python',
      location: '',
      sendMessage: vi.fn(),
      contentsManager: {} as Contents.IManager,
      mountDrive: true,
    });

    try {
      // Interrupt before initialize resolves: no-op (returns true, does not write SIGINT).
      expect(kernel.interrupt()).toBe(true);
      expect(Atomics.load(kernel.interruptBuffer!, 0)).toBe(0);

      finishInit!();
      await vi.waitFor(() => expect(finishPolicy).toBeDefined());
      expect(bufferDuringPolicy).toBe(0);

      // Interrupt while `_configurePackagePolicy` is actively running: still gated.
      expect(kernel.interrupt()).toBe(true);
      expect(Atomics.load(kernel.interruptBuffer!, 0)).toBe(0);

      finishPolicy!();
      await kernel.ready;

      // Once startup completes, interrupt() writes SIGINT as normal.
      expect(kernel.interrupt()).toBe(true);
      expect(Atomics.load(kernel.interruptBuffer!, 0)).toBe(PYODIDE_SIGINT);
    } finally {
      kernel.dispose();
    }
  });

  it('allocates SharedArrayBuffer(4), passes it to the coincident worker, clears around execute, and signals SIGINT on interrupt (#295)', async () => {
    const terminated = vi.fn();
    let workerUrl: string | URL | undefined;
    let initRemoteOpts: Record<string, unknown> | undefined;
    let bufferAtExecuteStart: number | undefined;
    let finishExecute: (() => void) | undefined;
    const pendingResults = new Map<number, string>();

    class FakeCoincidentWorker extends EventTarget {
      constructor(url: string | URL, _options?: WorkerOptions) {
        super();
        workerUrl = url;
      }
      postMessage(data: unknown) {
        const call = parseCoincidentPost(data);
        if (!call) return;
        const { id, sb, action, args } = call;
        if (!action) {
          const payload = pendingResults.get(id) ?? '';
          pendingResults.delete(id);
          queueMicrotask(() => writeCoincidentPhase2(sb, payload));
          return;
        }
        if (action === 'initialize') {
          initRemoteOpts = args?.[0] as Record<string, unknown>;
          queueMicrotask(() => replyCoincident(sb, pendingResults, id));
          return;
        }
        if (action === 'execute') {
          if (isPackagePolicyCall(args?.[1])) {
            queueMicrotask(() =>
              replyCoincident(sb, pendingResults, id, { status: 'ok', execution_count: 1 }),
            );
            return;
          }
          const buf = initRemoteOpts?.interruptBuffer as Int32Array | undefined;
          bufferAtExecuteStart = buf ? Atomics.load(buf, 0) : undefined;
          finishExecute = () =>
            queueMicrotask(() =>
              replyCoincident(sb, pendingResults, id, {
                status: 'error',
                ename: 'KeyboardInterrupt',
                evalue: '',
                traceback: ['KeyboardInterrupt'],
              }),
            );
          return;
        }
        if (action === 'complete') {
          const buf = initRemoteOpts?.interruptBuffer as Int32Array | undefined;
          const seen = buf ? Atomics.load(buf, 0) : -1;
          queueMicrotask(() =>
            replyCoincident(sb, pendingResults, id, {
              status: 'ok',
              matches: [String(seen)],
              cursor_start: 0,
              cursor_end: 0,
              metadata: {},
            }),
          );
        }
      }
      terminate() {
        terminated();
      }
    }

    vi.stubGlobal('Worker', FakeCoincidentWorker);
    vi.stubGlobal('crossOriginIsolated', true);

    const kernel = createPyodideKernel({
      id: 'k-py-iso',
      name: 'python',
      location: '',
      sendMessage: vi.fn(),
      contentsManager: {} as Contents.IManager,
      mountDrive: true,
    });

    await kernel.ready;

    expect(canInterruptInPlace()).toBe(true);
    expect(kernel.canInterruptInPlace).toBe(true);
    expect(String(workerUrl)).toContain('pyodide-coincident.worker');
    const sharedBuf = kernel.interruptBuffer;
    expect(sharedBuf).toBeInstanceOf(Int32Array);
    expect(sharedBuf!.buffer).toBeInstanceOf(SharedArrayBuffer);
    expect(sharedBuf!.buffer.byteLength).toBe(4);
    expect(Atomics.load(sharedBuf!, 0)).toBe(0);

    // Worker received the exact same SharedArrayBuffer in remote initialize options.
    const workerBuf = initRemoteOpts?.interruptBuffer as Int32Array;
    expect(workerBuf).toBeInstanceOf(Int32Array);
    expect(workerBuf.buffer).toBe(sharedBuf!.buffer);

    // Simulate a stale SIGINT left before the next execute_request starts.
    expect(kernel.interrupt()).toBe(true);
    expect(Atomics.load(sharedBuf!, 0)).toBe(PYODIDE_SIGINT);
    expect(terminated).not.toHaveBeenCalled();

    // Starting executeRequest clears the stale 2 back to 0 before entering Python.
    const execPromise = kernel.executeRequest({
      code: 'while True: pass',
      silent: false,
      store_history: true,
      allow_stdin: true,
      stop_on_error: true,
    });
    await vi.waitFor(() => expect(finishExecute).toBeDefined());
    expect(bufferAtExecuteStart).toBe(0);

    // Signaling interrupt mid-execution writes 2 without terminating the Worker.
    expect(kernel.interrupt()).toBe(true);
    expect(Atomics.load(sharedBuf!, 0)).toBe(PYODIDE_SIGINT);
    expect(terminated).not.toHaveBeenCalled();

    // An incoming input_reply while executing does not clobber the pending interrupt.
    const inputReplyMsg = KernelMessage.createMessage({
      channel: 'stdin',
      msgType: 'input_reply',
      session: 's1',
      content: { status: 'ok', value: 'ignored' },
    });
    await kernel.handleMessage(inputReplyMsg);
    expect(Atomics.load(sharedBuf!, 0)).toBe(PYODIDE_SIGINT);

    // Completing executeRequest clears the buffer back to 0 in `finally`.
    finishExecute!();
    const reply = await execPromise;
    expect(reply.status).toBe('error');
    expect(Atomics.load(sharedBuf!, 0)).toBe(0);

    // Even if a late interrupt fires while idle, a subsequent non-stdin request clears it.
    expect(kernel.interrupt()).toBe(true);
    expect(Atomics.load(sharedBuf!, 0)).toBe(PYODIDE_SIGINT);
    const completeMsg = KernelMessage.createMessage({
      channel: 'shell',
      msgType: 'complete_request',
      session: 's1',
      content: { code: 'x', cursor_pos: 1 },
    });
    await kernel.handleMessage(completeMsg);
    expect(Atomics.load(sharedBuf!, 0)).toBe(0);

    // Disposing zeroes the buffer, clears references, and terminates the Worker.
    expect(kernel.interrupt()).toBe(true);
    expect(Atomics.load(sharedBuf!, 0)).toBe(PYODIDE_SIGINT);
    kernel.dispose();
    expect(Atomics.load(sharedBuf!, 0)).toBe(0);
    expect(kernel.canInterruptInPlace).toBe(false);
    expect(kernel.interruptBuffer).toBeUndefined();
    expect(kernel.interrupt()).toBe(false);
    expect(terminated).toHaveBeenCalledTimes(1);
  });

  it('returns empty stdin immediately without emitting input_request when interrupt() precedes processStdinRequest (#295)', async () => {
    let channel = '';
    let dispatchFromWorker: ((event: MessageEvent) => void) | undefined;
    const pendingResults = new Map<number, string>();
    const sentMessages: KernelMessage.IMessage[] = [];

    class StdinRaceWorker extends EventTarget {
      constructor() {
        super();
        dispatchFromWorker = event => {
          this.dispatchEvent(event);
        };
      }
      postMessage(data: unknown) {
        const call = parseCoincidentPost(data);
        if (!call) return;
        channel = call.channel;
        const { id, sb, action, args } = call;
        if (!action) {
          const payload = pendingResults.get(id) ?? '';
          pendingResults.delete(id);
          queueMicrotask(() => writeCoincidentPhase2(sb, payload));
          return;
        }
        if (action === 'initialize') {
          queueMicrotask(() => replyCoincident(sb, pendingResults, id));
        } else if (action === 'execute' && isPackagePolicyCall(args?.[1])) {
          queueMicrotask(() =>
            replyCoincident(sb, pendingResults, id, { status: 'ok', execution_count: 1 }),
          );
        }
      }
      terminate() {}
    }

    vi.stubGlobal('Worker', StdinRaceWorker);
    vi.stubGlobal('crossOriginIsolated', true);

    const kernel = createPyodideKernel({
      id: 'k-py-stdin-race',
      name: 'python',
      location: '',
      sendMessage: msg => sentMessages.push(msg),
      contentsManager: {} as Contents.IManager,
      mountDrive: true,
    });

    try {
      await kernel.ready;

      // Interrupt arrives BEFORE the worker's `processStdinRequest` RPC hits the main thread.
      expect(kernel.interrupt()).toBe(true);
      expect(Atomics.load(kernel.interruptBuffer!, 0)).toBe(PYODIDE_SIGINT);

      const sb = new Int32Array(new SharedArrayBuffer(8));
      dispatchFromWorker!(
        new MessageEvent('message', {
          data: {
            [channel]: [99, sb, 'processStdinRequest', [{ prompt: 'Wait: ', password: false }]],
          },
        }),
      );

      // Main thread immediately unlocks `sb` with `""` and emits NO orphaned `input_request`.
      await vi.waitFor(() => expect(Atomics.load(sb, 0)).toBe(1));
      expect(sentMessages.filter(m => m.header.msg_type === 'input_request')).toHaveLength(0);
      const len = Atomics.load(sb, 1);
      expect(len).toBe(2); // JSON.stringify("") === '""'
      const sb2 = new Int32Array(new SharedArrayBuffer(len * 2 + ((len * 2) % 4)));
      dispatchFromWorker!(new MessageEvent('message', { data: { [channel]: [99, sb2] } }));
      await vi.waitFor(() => expect(Atomics.load(sb2, 0)).not.toBe(0));
      const decoded = new TextDecoder('utf-16').decode(new Uint16Array(sb2.buffer).slice(0, len));
      expect(JSON.parse(decoded)).toBe('');
    } finally {
      kernel.dispose();
    }
  });

  it('interrupts an isolated Pyodide kernel in place through CdpAwareKernelClient without restarting (#295)', async () => {
    const { createLiteParts } = await import('./lite');
    const created: Array<{ terminated: ReturnType<typeof vi.fn<() => void>>; buf?: Int32Array }> =
      [];
    const pendingResults = new Map<number, string>();

    class FakeIsolatedWorker extends EventTarget {
      entry: { terminated: ReturnType<typeof vi.fn<() => void>>; buf?: Int32Array };
      constructor() {
        super();
        this.entry = { terminated: vi.fn<() => void>() };
        created.push(this.entry);
      }
      postMessage(data: unknown) {
        const call = parseCoincidentPost(data);
        if (!call) return;
        const { id, sb, action, args } = call;
        if (!action) {
          const payload = pendingResults.get(id) ?? '';
          pendingResults.delete(id);
          queueMicrotask(() => writeCoincidentPhase2(sb, payload));
          return;
        }
        if (action === 'initialize') {
          this.entry.buf = (args?.[0] as { interruptBuffer?: Int32Array } | undefined)
            ?.interruptBuffer;
          queueMicrotask(() => replyCoincident(sb, pendingResults, id));
        } else if (action === 'execute' && isPackagePolicyCall(args?.[1])) {
          queueMicrotask(() =>
            replyCoincident(sb, pendingResults, id, { status: 'ok', execution_count: 1 }),
          );
        }
      }
      terminate() {
        this.entry.terminated();
      }
    }

    vi.stubGlobal('Worker', FakeIsolatedWorker);
    vi.stubGlobal('crossOriginIsolated', true);

    const parts = await createLiteParts();
    try {
      const model = await parts.kernelClient.startNew({ name: 'python', location: '' });
      const kernel = (await parts.kernelClient.getModel(model.id)) as GanymedePyodideKernel;
      await kernel.ready;
      expect(created).toHaveLength(1);
      expect(created[0]!.buf).toBeInstanceOf(Int32Array);

      await parts.kernelClient.interrupt(model.id);

      // Same Worker stays alive; SIGINT (2) was written into the shared buffer.
      expect(created).toHaveLength(1);
      expect(created[0]!.terminated).not.toHaveBeenCalled();
      expect(Atomics.load(created[0]!.buf!, 0)).toBe(PYODIDE_SIGINT);
    } finally {
      parts.dispose();
    }
  });

  it('survives fast coincident worker replies that mutate SharedArrayBuffer before Atomics.waitAsync (#295)', async () => {
    const pendingResults = new Map<number, string>();

    class InstantReplyWorker extends EventTarget {
      postMessage(data: unknown) {
        const call = parseCoincidentPost(data);
        if (!call) return;
        const { id, sb, action } = call;
        // Mutate `sb` synchronously BEFORE coincident enters `Atomics.waitAsync`,
        // forcing `{ async: false, value: 'not-equal' }` in both RPC phases.
        if (!action) {
          const payload = pendingResults.get(id) ?? '';
          pendingResults.delete(id);
          writeCoincidentPhase2(sb, payload);
          return;
        }
        if (action === 'initialize') {
          replyCoincident(sb, pendingResults, id);
          return;
        }
        if (action === 'execute') {
          replyCoincident(sb, pendingResults, id, { status: 'ok', payload: [] });
        }
      }
      terminate() {}
    }

    vi.stubGlobal('Worker', InstantReplyWorker);
    vi.stubGlobal('crossOriginIsolated', true);

    const kernel = createPyodideKernel({
      id: 'k-py-fast',
      name: 'python',
      location: '',
      sendMessage: vi.fn(),
      contentsManager: {} as Contents.IManager,
      mountDrive: true,
    });
    try {
      await kernel.ready;
      const reply = await kernel.executeRequest({
        code: '1 + 1',
        silent: false,
        store_history: true,
        allow_stdin: true,
        stop_on_error: true,
      });
      expect(reply.status).toBe('ok');
    } finally {
      kernel.dispose();
    }
  });

  it('falls back to restarting the Pyodide kernel and delivers status: restarting before restart() when interrupting an actively executing cell (#295)', async () => {
    const { createLiteServices } = await import('./lite');
    const created: Array<{ terminated: ReturnType<typeof vi.fn<() => void>> }> = [];
    const events: string[] = [];

    class FakeUnisolatedWorker extends EventTarget {
      entry: { terminated: ReturnType<typeof vi.fn<() => void>> };
      constructor() {
        super();
        this.entry = { terminated: vi.fn<() => void>() };
        created.push(this.entry);
      }
      postMessage(data: unknown) {
        const msg = data as ComlinkApplyMsg | null;
        if (msg?.type === 'APPLY' && msg.id && msg.path?.[0] === 'initialize') {
          const id = msg.id;
          queueMicrotask(() => {
            this.dispatchEvent(
              new MessageEvent('message', { data: { id, type: 'RAW', value: undefined } }),
            );
          });
        } else if (msg?.type === 'APPLY' && msg.id && msg.path?.[0] === 'execute') {
          const id = msg.id;
          // Answer only `#1036`'s package-policy setup; hang user `execute_request`
          // to mirror a running `while True: pass` cell.
          if (isPackagePolicyCall(msg.argumentList?.[1]?.value)) {
            queueMicrotask(() => {
              this.dispatchEvent(
                new MessageEvent('message', {
                  data: { id, type: 'RAW', value: { status: 'ok', execution_count: 1 } },
                }),
              );
            });
          } else {
            events.push('execute:started');
          }
        }
      }
      terminate() {
        this.entry.terminated();
      }
    }

    vi.stubGlobal('Worker', FakeUnisolatedWorker);
    vi.stubGlobal('crossOriginIsolated', false);

    const services = await createLiteServices();
    try {
      const conn = await services.kernels.startNew({ name: 'python' });
      await conn.info;
      expect(created).toHaveLength(1);

      const received: KernelMessage.IMessage[] = [];
      let sawDisconnected = false;
      conn.anyMessage.connect((_, { msg, direction }) => {
        if (direction !== 'recv') return;
        received.push(msg);
        if (
          msg.channel === 'iopub' &&
          msg.header.msg_type === 'status' &&
          (msg.content as { execution_state?: string; reason?: string }).execution_state ===
            'restarting' &&
          (msg.content as { execution_state?: string; reason?: string }).reason ===
            UNISOLATED_INTERRUPT_REASON
        ) {
          events.push('status:restarting');
        }
      });
      conn.connectionStatusChanged.connect((_, status) => {
        if (status === 'disconnected') sawDisconnected = true;
      });
      conn.statusChanged.connect((_, status) => {
        if (status === 'autorestarting') events.push('status:autorestarting');
      });

      // Start an actively executing cell that never finishes on its own.
      const future = conn.requestExecute({ code: 'while True: pass' });
      future.done.catch(() => {});
      await vi.waitFor(() => expect(events).toContain('execute:started'));

      // Concurrent interrupts while restarting deduplicate to one restart.
      await Promise.all([conn.interrupt(), conn.interrupt()]);
      events.push('restart:complete');

      // Old Worker was terminated and a fresh Worker was spawned for the same kernel id.
      expect(created).toHaveLength(2);
      expect(created[0]!.terminated).toHaveBeenCalled();
      expect(created[1]!.terminated).not.toHaveBeenCalled();

      // Client received `status: restarting` with `parent_header: {}` and processed
      // `autorestarting` (clearing the active future) BEFORE restart() finished.
      const restartMsg = received.find(
        m =>
          m.channel === 'iopub' &&
          m.header.msg_type === 'status' &&
          (m.content as { execution_state?: string; reason?: string }).execution_state ===
            'restarting' &&
          (m.content as { execution_state?: string; reason?: string }).reason ===
            UNISOLATED_INTERRUPT_REASON,
      );
      expect(restartMsg).toBeDefined();
      expect(restartMsg!.parent_header).toEqual({});
      expect(events.indexOf('status:restarting')).toBeLessThan(
        events.indexOf('status:autorestarting'),
      );
      expect(events.indexOf('status:autorestarting')).toBeLessThan(
        events.indexOf('restart:complete'),
      );
      expect(future.isDisposed).toBe(true);
      expect(sawDisconnected).toBe(false);

      // Connection reconnects cleanly to the restarted kernel.
      await vi.waitFor(() => expect(conn.connectionStatus).toBe('connected'));
    } finally {
      services.dispose();
    }
  });

  it('falls back to a connected client session when kernel.parentHeader.session is stale (#295)', async () => {
    const { createLiteServices } = await import('./lite');

    class FakeUnisolatedWorker extends EventTarget {
      postMessage(data: unknown) {
        const msg = data as ComlinkApplyMsg | null;
        if (msg?.type === 'APPLY' && msg.id && msg.path?.[0] === 'initialize') {
          const id = msg.id;
          queueMicrotask(() => {
            this.dispatchEvent(
              new MessageEvent('message', { data: { id, type: 'RAW', value: undefined } }),
            );
          });
        } else if (msg?.type === 'APPLY' && msg.id && msg.path?.[0] === 'execute') {
          const id = msg.id;
          queueMicrotask(() => {
            this.dispatchEvent(
              new MessageEvent('message', {
                data: { id, type: 'RAW', value: { status: 'ok', execution_count: 1 } },
              }),
            );
          });
        }
      }
      terminate() {}
    }

    vi.stubGlobal('Worker', FakeUnisolatedWorker);
    vi.stubGlobal('crossOriginIsolated', false);

    const services = await createLiteServices();
    try {
      // Client A runs a cell so `kernel.parentHeader.session` records Client A's id.
      const connA = await services.kernels.startNew({ name: 'python' });
      await connA.info;
      await connA.requestExecute({ code: 'x = 1' }).done;

      // Client B joins the same kernel, then Client A disconnects so its session is stale.
      const connB = services.kernels.connectTo({ model: connA.model });
      await connB.info;
      connA.dispose();
      // Let mock-socket close propagate and remove Client A from `_clients` / `_kernelClients`.
      await new Promise(resolve => setTimeout(resolve, 10));

      const receivedByB: KernelMessage.IMessage[] = [];
      connB.anyMessage.connect((_, { msg, direction }) => {
        if (direction === 'recv') receivedByB.push(msg);
      });

      await connB.interrupt();

      // Client B still receives the unisolated restart status broadcast.
      expect(
        receivedByB.some(
          m =>
            m.channel === 'iopub' &&
            m.header.msg_type === 'status' &&
            (m.content as { execution_state?: string; reason?: string }).execution_state ===
              'restarting' &&
            (m.content as { execution_state?: string; reason?: string }).reason ===
              UNISOLATED_INTERRUPT_REASON,
        ),
      ).toBe(true);
      await vi.waitFor(() => expect(connB.connectionStatus).toBe('connected'));
    } finally {
      services.dispose();
    }
  });

  it('does not resurrect a non-isolated Pyodide kernel disposed mid-interrupt (#295)', async () => {
    const { createLiteParts } = await import('./lite');
    const created: Array<{ terminated: ReturnType<typeof vi.fn<() => void>> }> = [];

    class FakeWorker extends EventTarget {
      entry: { terminated: ReturnType<typeof vi.fn<() => void>> };
      constructor() {
        super();
        this.entry = { terminated: vi.fn<() => void>() };
        created.push(this.entry);
      }
      postMessage() {}
      terminate() {
        this.entry.terminated();
      }
    }

    vi.stubGlobal('Worker', FakeWorker);
    vi.stubGlobal('crossOriginIsolated', false);

    const parts = await createLiteParts();
    const model = await parts.kernelClient.startNew({ name: 'python', location: '' });
    expect(created).toHaveLength(1);

    const interruptPromise = parts.kernelClient.interrupt(model.id);
    // Dispose immediately while interrupt is yielding before restart().
    parts.dispose();
    await interruptPromise;

    expect(created).toHaveLength(1);
    expect(parts.hasKernel(model.id)).toBe(false);
  });

  it('terminates running Pyodide kernel Workers when createLiteParts is disposed', async () => {
    const { createLiteParts } = await import('./lite');
    const terminated = vi.fn();

    class FakeWorker extends EventTarget {
      postMessage() {}
      terminate() {
        terminated();
      }
    }

    vi.stubGlobal('Worker', FakeWorker);
    vi.stubGlobal('crossOriginIsolated', false);

    const parts = await createLiteParts();
    const model = await parts.kernelClient.startNew({ name: 'python', location: '' });
    expect(parts.hasKernel(model.id)).toBe(true);

    parts.dispose();
    expect(terminated).toHaveBeenCalledTimes(1);
    expect(parts.hasKernel(model.id)).toBe(false);
  });

  it('does not attach worker message listeners to window when imported', async () => {
    vi.resetModules();
    const addListener = vi.spyOn(window, 'addEventListener');
    await import('./pyodide-kernel');
    const messageCalls = addListener.mock.calls.filter(([type]) => type === 'message');
    expect(messageCalls).toEqual([]);
  });

  it('aborts pending service-worker wait and never spawns a Worker when createLiteParts is disposed mid-start', async () => {
    const { createLiteParts } = await import('./lite');
    const workerCtor = vi.fn();

    class SpyWorker extends EventTarget {
      constructor(...args: unknown[]) {
        super();
        workerCtor(...args);
      }
      postMessage() {}
      terminate() {}
    }

    vi.stubGlobal('Worker', SpyWorker);
    vi.stubGlobal('crossOriginIsolated', false);

    const prevSw = Object.getOwnPropertyDescriptor(navigator, 'serviceWorker');
    Object.defineProperty(navigator, 'serviceWorker', {
      configurable: true,
      value: {
        controller: null,
        register: vi.fn(() => Promise.resolve()),
        ready: new Promise(() => {}),
        addEventListener: vi.fn(),
      },
    });

    try {
      const parts = await createLiteParts();
      const startPromise = parts.kernelClient.startNew({ name: 'python', location: '' });
      // Allow `create` to enter `waitForServiceWorker`.
      await new Promise(resolve => setTimeout(resolve, 10));

      const t0 = Date.now();
      parts.dispose();
      await expect(startPromise).rejects.toThrow(/disposed/i);
      expect(Date.now() - t0).toBeLessThan(1_000);
      expect(workerCtor).not.toHaveBeenCalled();
      expect(await parts.kernelClient.listRunning()).toEqual([]);

      // Starting after dispose also rejects immediately without creating a Worker.
      await expect(parts.kernelClient.startNew({ name: 'python', location: '' })).rejects.toThrow(
        /disposed/i,
      );
      expect(workerCtor).not.toHaveBeenCalled();
    } finally {
      if (prevSw) Object.defineProperty(navigator, 'serviceWorker', prevSw);
      else delete (navigator as { serviceWorker?: unknown }).serviceWorker;
    }
  });

  it('encodes incoming UI -> Python binary buffers in comm_open, comm_msg, and comm_close across coincident JSON (#292)', async () => {
    const { decodeCoincidentMessage } = await import('./coincident-buffers');
    const pendingResults = new Map<number, string>();
    const commCalls: Array<{ action: string; wireMsg: unknown }> = [];

    class CommCoincidentWorker extends EventTarget {
      postMessage(data: unknown) {
        const call = parseCoincidentPost(data);
        if (!call) return;
        const { id, sb, action, args } = call;
        if (!action) {
          const payload = pendingResults.get(id) ?? '';
          pendingResults.delete(id);
          queueMicrotask(() => writeCoincidentPhase2(sb, payload));
          return;
        }
        if (action === 'initialize') {
          queueMicrotask(() => replyCoincident(sb, pendingResults, id));
          return;
        }
        if (action === 'execute' && isPackagePolicyCall(args?.[1])) {
          queueMicrotask(() =>
            replyCoincident(sb, pendingResults, id, { status: 'ok', execution_count: 1 }),
          );
          return;
        }
        if (action === 'commOpen' || action === 'commMsg' || action === 'commClose') {
          // Simulate coincident's JSON serializer across the Worker boundary.
          commCalls.push({ action, wireMsg: JSON.parse(JSON.stringify(args?.[0])) });
          queueMicrotask(() => replyCoincident(sb, pendingResults, id));
        }
      }
      terminate() {}
    }

    vi.stubGlobal('Worker', CommCoincidentWorker);
    vi.stubGlobal('crossOriginIsolated', true);

    const kernel = createPyodideKernel({
      id: 'k-py-comm-in',
      name: 'python',
      location: '',
      sendMessage: vi.fn(),
      contentsManager: {} as Contents.IManager,
      mountDrive: false,
    });
    try {
      await kernel.ready;

      const openBytes = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x00, 0xfe]);
      const msgBytes = new Uint8Array([0xde, 0xad, 0xbe, 0xef, 0x01]);
      const closeBytes = new Uint8Array([0xca, 0xfe, 0xba, 0xbe]);

      await kernel.handleMessage(
        KernelMessage.createMessage({
          channel: 'shell',
          msgType: 'comm_open',
          session: 's1',
          content: { comm_id: 'c-1', target_name: 'jupyter.widget', data: {} },
          buffers: [openBytes],
        }),
      );
      await kernel.handleMessage(
        KernelMessage.createMessage({
          channel: 'shell',
          msgType: 'comm_msg',
          session: 's1',
          content: { comm_id: 'c-1', data: { method: 'update' } },
          buffers: [msgBytes],
        }),
      );
      await kernel.handleMessage(
        KernelMessage.createMessage({
          channel: 'shell',
          msgType: 'comm_close',
          session: 's1',
          content: { comm_id: 'c-1', data: {} },
          buffers: [closeBytes],
        }),
      );

      expect(commCalls.map(c => c.action)).toEqual(['commOpen', 'commMsg', 'commClose']);
      const expected = [openBytes, msgBytes, closeBytes];
      commCalls.forEach((call, idx) => {
        const decoded = decodeCoincidentMessage(call.wireMsg) as { buffers: unknown[] };
        expect(decoded.buffers).toHaveLength(1);
        expect(decoded.buffers[0]).toBeInstanceOf(Uint8Array);
        expect([...(decoded.buffers[0] as Uint8Array)]).toEqual([...expected[idx]!]);
      });
    } finally {
      kernel.dispose();
    }
  });

  it('createLiteParts wraps custom ContentsManager for DriveFS and emits status: starting while Pyodide boots (#292)', async () => {
    const { createLiteServices } = await import('./lite');
    let channel = '';
    let dispatchFromWorker: ((event: MessageEvent) => void) | undefined;
    let finishInit: (() => void) | undefined;
    const pendingResults = new Map<number, string>();

    class BootAndDriveWorker extends EventTarget {
      constructor() {
        super();
        dispatchFromWorker = event => this.dispatchEvent(event);
      }
      postMessage(data: unknown) {
        const call = parseCoincidentPost(data);
        if (!call) return;
        channel = call.channel;
        const { id, sb, action, args } = call;
        if (!action) {
          const payload = pendingResults.get(id) ?? '';
          pendingResults.delete(id);
          queueMicrotask(() => writeCoincidentPhase2(sb, payload));
          return;
        }
        if (action === 'initialize') {
          finishInit = () => queueMicrotask(() => replyCoincident(sb, pendingResults, id));
        } else if (action === 'execute' && isPackagePolicyCall(args?.[1])) {
          queueMicrotask(() =>
            replyCoincident(sb, pendingResults, id, { status: 'ok', execution_count: 1 }),
          );
        }
      }
      terminate() {}
    }

    vi.stubGlobal('Worker', BootAndDriveWorker);
    vi.stubGlobal('crossOriginIsolated', true);

    const saveSpy = vi.fn(async (path: string, opts?: Partial<Contents.IModel>) => ({
      name: path,
      path,
      type: 'file',
      format: opts?.format ?? 'text',
      content: opts?.content ?? '',
      created: '',
      last_modified: '',
      mimetype: null,
      writable: true,
    }));
    const getSpy = vi.fn(async () => {
      throw new Error('should not be called');
    });
    const customContents = {
      save: saveSpy,
      get: getSpy,
      delete: vi.fn(),
      rename: vi.fn(),
      newUntitled: vi.fn(),
      copy: vi.fn(),
      createCheckpoint: vi.fn(),
      listCheckpoints: vi.fn(),
      restoreCheckpoint: vi.fn(),
      deleteCheckpoint: vi.fn(),
      getDownloadUrl: vi.fn(),
      dispose: vi.fn(),
      isDisposed: false,
      fileChanged: { connect: vi.fn(), disconnect: vi.fn() },
    } as unknown as import('@jupyterlab/services').ContentsManager;

    const services = await createLiteServices({ contents: customContents });
    try {
      const conn = await services.kernels.startNew({ name: 'python' });
      const statuses: string[] = [];
      conn.anyMessage.connect((_, { msg, direction }) => {
        if (direction === 'recv' && msg.channel === 'iopub' && msg.header.msg_type === 'status') {
          statuses.push((msg.content as { execution_state: string }).execution_state);
        }
      });

      // Before `initialize` resolves, awaiting `conn.info` triggers `onWaitingForReady` -> `status: starting`.
      const infoPromise = conn.info;
      await vi.waitFor(() => expect(statuses).toContain('starting'));
      expect(finishInit).toBeDefined();

      // DriveFS mknod on the wrapped custom contents fills empty text content instead of omitting it.
      const sbMknod = new Int32Array(new SharedArrayBuffer(8));
      dispatchFromWorker!(
        new MessageEvent('message', {
          data: {
            [channel]: [
              77,
              sbMknod,
              'processDriveRequest',
              [{ method: 'mknod', path: '/notes.txt', data: { mode: 33188 } }],
            ],
          },
        }),
      );
      await vi.waitFor(() => expect(Atomics.load(sbMknod, 0)).toBe(1));
      expect(saveSpy).toHaveBeenCalledWith('notes.txt', {
        type: 'file',
        content: '',
        format: 'text',
      });

      // DriveFS traversal request is blocked by `wrapDriveContents` and never reaches `customContents.get`.
      const sbEscape = new Int32Array(new SharedArrayBuffer(8));
      dispatchFromWorker!(
        new MessageEvent('message', {
          data: {
            [channel]: [
              78,
              sbEscape,
              'processDriveRequest',
              [{ method: 'get', path: '../kernels' }],
            ],
          },
        }),
      );
      await vi.waitFor(() => expect(Atomics.load(sbEscape, 0)).toBe(1));
      expect(getSpy).not.toHaveBeenCalled();

      // Finish Pyodide boot and confirm `conn.info` settles cleanly.
      finishInit!();
      await infoPromise;
    } finally {
      services.dispose();
    }
  });

  it('advertises variable_inspector (debugger: false), uses pyodide-comlink.worker when non-isolated, and wraps debug_request in iopub busy/idle (#1119)', async () => {
    const { PYODIDE_DEBUG_INFO, PYODIDE_DEBUG_REPLY_KEY, PYODIDE_DEBUG_REQUEST_KEY } =
      await import('./pyodide-inspector');
    const { canListVariables } = await import('./variables');

    let workerUrl: string | URL | undefined;
    const sentMessages: KernelMessage.IMessage[] = [];
    const seenDebugReqs: Array<{
      id: number;
      command: string;
      arguments: Record<string, unknown>;
    }> = [];

    class DebugComlinkWorker extends EventTarget {
      constructor(url: string | URL) {
        super();
        workerUrl = url;
      }
      postMessage(data: unknown) {
        const msg = data as ComlinkApplyMsg & {
          [PYODIDE_DEBUG_REQUEST_KEY]?: {
            id: number;
            command: string;
            arguments: Record<string, unknown>;
          };
        };
        if (msg.type === 'APPLY' && msg.id && msg.path?.[0] === 'initialize') {
          queueMicrotask(() => {
            this.dispatchEvent(
              new MessageEvent('message', {
                data: { id: msg.id, type: 'RAW', value: undefined },
              }),
            );
          });
          return;
        }
        if (msg.type === 'APPLY' && msg.id && msg.path?.[0] === 'execute') {
          queueMicrotask(() => {
            this.dispatchEvent(
              new MessageEvent('message', {
                data: { id: msg.id, type: 'RAW', value: { status: 'ok', execution_count: 1 } },
              }),
            );
          });
          return;
        }
        const dbg = msg[PYODIDE_DEBUG_REQUEST_KEY];
        if (dbg) {
          seenDebugReqs.push(dbg);
          const body =
            dbg.command === 'inspectVariables'
              ? { variables: [{ name: 'x', value: '42', type: 'int', variablesReference: 0 }] }
              : dbg.command === 'variables'
                ? { variables: [], total: 0, totalMatched: 0 }
                : { data: { 'text/plain': '42' }, metadata: {} };
          queueMicrotask(() => {
            this.dispatchEvent(
              new MessageEvent('message', {
                data: {
                  [PYODIDE_DEBUG_REPLY_KEY]: { id: dbg.id, success: true, body },
                },
              }),
            );
          });
        }
      }
      terminate() {}
    }

    vi.stubGlobal('Worker', DebugComlinkWorker);
    vi.stubGlobal('crossOriginIsolated', false);

    const kernel = createPyodideKernel({
      id: 'k-py-dbg-comlink',
      name: 'python',
      location: '',
      sendMessage: msg => sentMessages.push(msg),
      contentsManager: {} as Contents.IManager,
      mountDrive: false,
    });

    try {
      expect(String(workerUrl)).toContain('pyodide-comlink.worker');
      const info = (await kernel.kernelInfoRequest()) as unknown as {
        debugger?: boolean;
        supported_features?: string[];
      };
      expect(info.debugger).toBe(false);
      expect(info.supported_features).toEqual(['variable_inspector', 'kernel subshells']);
      expect(
        await canListVariables({
          info: Promise.resolve(info as unknown as KernelMessage.IInfoReply),
          requestDebug: vi.fn() as never,
        }),
      ).toBe(true);

      const sendDebug = (command: string, args: Record<string, unknown> = {}, seq = 1) =>
        kernel.handleMessage(
          KernelMessage.createMessage({
            channel: 'control',
            msgType: 'debug_request',
            session: 'sess-1',
            content: { type: 'request', seq, command, arguments: args } as never,
          }),
        );

      sentMessages.length = 0;
      await sendDebug('debugInfo', {}, 1);
      await sendDebug('inspectVariables', {}, 2);
      await sendDebug('variables', { variablesReference: 1, start: 0, count: 50 }, 3);
      await sendDebug('richInspectVariables', { variableName: 'x' }, 4);
      await sendDebug('setBreakpoints', {}, 5);

      // Each debug_request emits busy -> debug_reply -> idle so KernelControlFutureHandler resolves.
      const replies = sentMessages.filter(
        m => m.channel === 'control' && m.header.msg_type === 'debug_reply',
      );
      const statuses = sentMessages.filter(
        m => m.channel === 'iopub' && m.header.msg_type === 'status',
      );
      expect(replies).toHaveLength(5);
      expect(statuses.map(m => (m.content as { execution_state: string }).execution_state)).toEqual(
        ['busy', 'idle', 'busy', 'idle', 'busy', 'idle', 'busy', 'idle', 'busy', 'idle'],
      );

      expect(replies[0]!.content).toMatchObject({
        command: 'debugInfo',
        request_seq: 1,
        success: true,
        body: PYODIDE_DEBUG_INFO,
      });
      expect(replies[1]!.content).toMatchObject({
        command: 'inspectVariables',
        request_seq: 2,
        success: true,
        body: { variables: [{ name: 'x', value: '42', type: 'int', variablesReference: 0 }] },
      });
      expect(replies[2]!.content).toMatchObject({
        command: 'variables',
        request_seq: 3,
        success: true,
        body: { variables: [], total: 0, totalMatched: 0 },
      });
      expect(replies[3]!.content).toMatchObject({
        command: 'richInspectVariables',
        request_seq: 4,
        success: true,
        body: { data: { 'text/plain': '42' }, metadata: {} },
      });
      expect(replies[4]!.content).toMatchObject({
        command: 'setBreakpoints',
        request_seq: 5,
        success: false,
        message: 'Unsupported debug command: setBreakpoints',
      });

      // Only the 3 worker-backed commands crossed into the worker (debugInfo and setBreakpoints answered on main thread).
      expect(seenDebugReqs.map(r => r.command)).toEqual([
        'inspectVariables',
        'variables',
        'richInspectVariables',
      ]);
    } finally {
      kernel.dispose();
    }
  });

  it('answers DefaultKernelConnection.requestDebug() end to end via createLiteServices without flapping kernel.statusChanged (#1119)', async () => {
    const { PageConfig } = await import('@jupyterlab/coreutils');
    const { untrackRequestStatuses } = await import('./kernel-status');
    const { createLiteServices } = await import('./lite');
    const { PYODIDE_DEBUG_REPLY_KEY, PYODIDE_DEBUG_REQUEST_KEY } =
      await import('./pyodide-inspector');
    const {
      canListVariables,
      childVariablesPage,
      inspectVariables,
      inspectorCapabilities,
      richInspectVariable,
    } = await import('./variables');

    const prevUntracked = PageConfig.getOption('untracked_message_types');
    untrackRequestStatuses();

    class E2eComlinkWorker extends EventTarget {
      postMessage(data: unknown) {
        const msg = data as ComlinkApplyMsg & {
          [PYODIDE_DEBUG_REQUEST_KEY]?: {
            id: number;
            command: string;
            arguments: Record<string, unknown>;
          };
        };
        if (msg.type === 'APPLY' && msg.id && msg.path?.[0] === 'initialize') {
          queueMicrotask(() =>
            this.dispatchEvent(
              new MessageEvent('message', { data: { id: msg.id, type: 'RAW', value: undefined } }),
            ),
          );
          return;
        }
        if (msg.type === 'APPLY' && msg.id && msg.path?.[0] === 'execute') {
          queueMicrotask(() =>
            this.dispatchEvent(
              new MessageEvent('message', {
                data: { id: msg.id, type: 'RAW', value: { status: 'ok', execution_count: 1 } },
              }),
            ),
          );
          return;
        }
        const dbg = msg[PYODIDE_DEBUG_REQUEST_KEY];
        if (dbg) {
          const body =
            dbg.command === 'inspectVariables'
              ? {
                  variables: [
                    {
                      name: 'items',
                      value: '[10, 20]',
                      type: 'list',
                      variablesReference: 1,
                      indexedVariables: 2,
                      collectionKind: 'array',
                      evaluateName: 'items',
                    },
                  ],
                }
              : dbg.command === 'variables'
                ? {
                    variables: [
                      {
                        name: '0',
                        value: '10',
                        type: 'int',
                        variablesReference: 0,
                        entryKind: 'index',
                      },
                    ],
                    total: 2,
                    totalMatched: 2,
                  }
                : { data: { 'text/plain': '[10, 20]' }, metadata: {} };
          queueMicrotask(() =>
            this.dispatchEvent(
              new MessageEvent('message', {
                data: { [PYODIDE_DEBUG_REPLY_KEY]: { id: dbg.id, success: true, body } },
              }),
            ),
          );
        }
      }
      terminate() {}
    }

    vi.stubGlobal('Worker', E2eComlinkWorker);
    vi.stubGlobal('crossOriginIsolated', false);

    const services = await createLiteServices();
    try {
      const conn = await services.kernels.startNew({ name: 'python' });
      expect(await canListVariables(conn)).toBe(true);
      await vi.waitFor(() => expect(conn.status).toBe('idle'));

      // Track kernel.statusChanged across all debug requests: must stay strictly empty!
      const statusFlaps: string[] = [];
      conn.statusChanged.connect((_, status) => statusFlaps.push(status));

      expect(await inspectorCapabilities(conn)).toEqual({
        paging: true,
        filter: true,
        sort: true,
        pureEvaluate: false,
      });
      const vars = await inspectVariables(conn);
      expect(vars).toHaveLength(1);
      expect(vars[0]!.name).toBe('items');

      const page = await childVariablesPage(conn, 1, { start: 0, count: 1 });
      expect(page.total).toBe(2);
      expect(page.variables[0]!.value).toBe('10');

      const rich = await richInspectVariable(conn, 'items');
      expect(rich).toEqual({ data: { 'text/plain': '[10, 20]' }, metadata: {} });

      // Unsupported DAP command also resolves (with success: false) instead of hanging.
      const unsupported = await conn.requestDebug({
        type: 'request',
        seq: 99,
        command: 'setBreakpoints',
        arguments: {},
      }).done;
      expect(unsupported.content.success).toBe(false);

      expect(statusFlaps).toEqual([]);
    } finally {
      services.dispose();
      PageConfig.setOption('untracked_message_types', prevUntracked);
    }
  });

  it('answers debug_request in isolated (coincident) mode and settles pending debug requests cleanly on terminateWorker() and direct dispose() (#1119)', async () => {
    const { PYODIDE_DEBUG_REPLY_KEY, PYODIDE_DEBUG_REQUEST_KEY } =
      await import('./pyodide-inspector');
    const pendingResults = new Map<number, string>();
    const sentMessages: KernelMessage.IMessage[] = [];
    let holdNextDebug = false;
    let postedDebug = false;

    class IsolatedDebugWorker extends EventTarget {
      postMessage(data: unknown) {
        const dbg = (
          data as {
            [PYODIDE_DEBUG_REQUEST_KEY]?: {
              id: number;
              command: string;
              arguments: Record<string, unknown>;
            };
          }
        )?.[PYODIDE_DEBUG_REQUEST_KEY];
        if (dbg) {
          postedDebug = true;
          if (!holdNextDebug) {
            queueMicrotask(() => {
              this.dispatchEvent(
                new MessageEvent('message', {
                  data: {
                    [PYODIDE_DEBUG_REPLY_KEY]: {
                      id: dbg.id,
                      success: true,
                      body: {
                        variables: [
                          { name: 'iso', value: '1', type: 'int', variablesReference: 0 },
                        ],
                      },
                    },
                  },
                }),
              );
            });
          }
          return;
        }
        const call = parseCoincidentPost(data);
        if (!call) return;
        const { id, sb, action, args } = call;
        if (!action) {
          const payload = pendingResults.get(id) ?? '';
          pendingResults.delete(id);
          queueMicrotask(() => writeCoincidentPhase2(sb, payload));
          return;
        }
        if (action === 'initialize') {
          queueMicrotask(() => replyCoincident(sb, pendingResults, id));
        } else if (action === 'execute' && isPackagePolicyCall(args?.[1])) {
          queueMicrotask(() =>
            replyCoincident(sb, pendingResults, id, { status: 'ok', execution_count: 1 }),
          );
        }
      }
      terminate() {}
    }

    vi.stubGlobal('Worker', IsolatedDebugWorker);
    vi.stubGlobal('crossOriginIsolated', true);

    const kernel = createPyodideKernel({
      id: 'k-py-dbg-iso',
      name: 'python',
      location: '',
      sendMessage: msg => sentMessages.push(msg),
      contentsManager: {} as Contents.IManager,
      mountDrive: true,
    });

    try {
      await kernel.ready;

      // Stale SIGINT is cleared when idle before inspectVariables runs.
      expect(kernel.interrupt()).toBe(true);
      expect(Atomics.load(kernel.interruptBuffer!, 0)).toBe(PYODIDE_SIGINT);

      await kernel.handleMessage(
        KernelMessage.createMessage({
          channel: 'control',
          msgType: 'debug_request',
          session: 's-iso',
          content: { type: 'request', seq: 1, command: 'inspectVariables', arguments: {} } as never,
        }),
      );
      expect(Atomics.load(kernel.interruptBuffer!, 0)).toBe(0);
      expect(
        sentMessages.find(m => m.channel === 'control' && m.header.msg_type === 'debug_reply')!
          .content,
      ).toMatchObject({
        command: 'inspectVariables',
        success: true,
        body: { variables: [{ name: 'iso', value: '1', type: 'int', variablesReference: 0 }] },
      });

      // Terminating the worker while a debug request is pending settles the promise with success: false without hanging.
      holdNextDebug = true;
      postedDebug = false;
      sentMessages.length = 0;
      const inFlight = kernel.handleMessage(
        KernelMessage.createMessage({
          channel: 'control',
          msgType: 'debug_request',
          session: 's-iso',
          content: { type: 'request', seq: 2, command: 'inspectVariables', arguments: {} } as never,
        }),
      );
      await vi.waitFor(() => expect(postedDebug).toBe(true));
      kernel.terminateWorker();
      await inFlight;
      expect(
        sentMessages.find(m => m.channel === 'control' && m.header.msg_type === 'debug_reply')!
          .content,
      ).toMatchObject({
        command: 'inspectVariables',
        success: false,
        message: 'Python worker was terminated.',
      });
    } finally {
      kernel.dispose();
    }

    // Calling dispose() directly (without terminateWorker()) while a debug request is pending settles cleanly with no post-dispose messages.
    holdNextDebug = true;
    postedDebug = false;
    sentMessages.length = 0;
    const kernel2 = createPyodideKernel({
      id: 'k-py-dbg-dispose',
      name: 'python',
      location: '',
      sendMessage: msg => sentMessages.push(msg),
      contentsManager: {} as Contents.IManager,
      mountDrive: true,
    });
    await kernel2.ready;
    const pendingOnDispose = kernel2.handleMessage(
      KernelMessage.createMessage({
        channel: 'control',
        msgType: 'debug_request',
        session: 's-dispose',
        content: { type: 'request', seq: 1, command: 'inspectVariables', arguments: {} } as never,
      }),
    );
    await vi.waitFor(() => expect(postedDebug).toBe(true));
    const countBeforeDispose = sentMessages.length;
    kernel2.dispose();
    await pendingOnDispose;
    expect(sentMessages.length).toBe(countBeforeDispose);
  });
});

describe.each([
  ['coincident (isolated)', true],
  ['Comlink', false],
])('kernel subshells (#1277), %s', (_path, isolated) => {
  type Sent = KernelMessage.IMessage & { content: Record<string, unknown> };

  function message(
    msgType: string,
    content: Record<string, unknown> = {},
    subshellId?: string,
    channel = 'shell',
  ): KernelMessage.IMessage {
    return {
      channel,
      header: {
        msg_id: crypto.randomUUID(),
        msg_type: msgType,
        session: 'sess-1',
        username: '',
        date: '',
        version: '5.5',
        ...(subshellId ? { subshell_id: subshellId } : {}),
      },
      parent_header: {},
      metadata: {},
      content,
    } as unknown as KernelMessage.IMessage;
  }

  /** A started kernel whose Worker calls are fakes; `execute` hangs until `finish()`. */
  function start() {
    const posted: unknown[] = [];
    vi.stubGlobal(
      'Worker',
      class extends EventTarget {
        postMessage(data: unknown) {
          posted.push(data);
        }
        terminate() {}
      },
    );
    vi.stubGlobal('crossOriginIsolated', false);
    const sent: Sent[] = [];
    const kernel = createPyodideKernel({
      id: 'k-sub',
      name: 'python',
      location: '',
      sendMessage: msg => sent.push(msg as Sent),
      contentsManager: {} as Contents.IManager,
      mountDrive: false,
    });
    let finish!: () => void;
    const remote = {
      execute: vi.fn(
        () =>
          new Promise(resolve => {
            finish = () => resolve({ status: 'ok', payload: [], user_expressions: {} });
          }),
      ),
      commOpen: vi.fn(async () => {}),
      commMsg: vi.fn(async () => {}),
      commClose: vi.fn(async () => {}),
      commInfo: vi.fn(async () => ({ status: 'ok', comms: {} })),
    };
    const buffer = isolated ? new Int32Array(new SharedArrayBuffer(4)) : undefined;
    Object.assign(kernel, {
      _remote: remote,
      _remoteKernel: remote,
      _interruptBuffer: buffer,
      _policyReady: Promise.resolve(),
      _startupComplete: true,
    });
    const ask = async (type: string, content: Record<string, unknown> = {}) => {
      const request = message(type, content, undefined, 'control');
      await kernel.handleMessage(request);
      return sent.filter(
        m => (m.parent_header as { msg_id?: string }).msg_id === request.header.msg_id,
      );
    };
    const create = async () =>
      (await ask('create_subshell_request'))[1]!.content.subshell_id as string;
    const runCell = async () => {
      const cell = message('execute_request', { code: 'await x', store_history: true });
      const done = kernel.handleMessage(cell);
      await vi.waitFor(() => expect(remote.execute).toHaveBeenCalled());
      return { cell, done, finish: () => finish() };
    };
    return { kernel, remote, sent, posted, buffer, ask, create, runCell };
  }

  it('creates, lists and deletes subshells on control, each with busy and idle', async () => {
    const { ask, create } = start();
    const replies = await ask('create_subshell_request');
    expect(replies.map(m => [m.channel, m.header.msg_type])).toEqual([
      ['iopub', 'status'],
      ['control', 'create_subshell_reply'],
      ['iopub', 'status'],
    ]);
    expect(replies.map(m => m.content.execution_state)).toEqual(['busy', undefined, 'idle']);
    const first = replies[1]!.content.subshell_id as string;
    const second = await create();
    expect((await ask('list_subshell_request'))[1]!.content).toEqual({
      status: 'ok',
      subshell_id: [first, second],
    });
    expect((await ask('delete_subshell_request', { subshell_id: first }))[1]!.content).toEqual({
      status: 'ok',
    });
    expect(
      (await ask('delete_subshell_request', { subshell_id: first }))[1]!.content,
    ).toMatchObject({ status: 'error', ename: 'SubshellNotFound' });
    expect((await ask('list_subshell_request'))[1]!.content.subshell_id).toEqual([second]);
  });

  it('answers a request on an unknown subshell with an error, and drops a comm message', async () => {
    const { kernel, remote, sent } = start();
    for (const type of ['comm_info_request', 'execute_request', 'comm_msg']) {
      await kernel.handleMessage(message(type, {}, 'nope'));
    }
    const replies = sent.filter(m => m.channel === 'shell');
    expect(replies.map(m => [m.header.msg_type, m.content.status, m.content.ename])).toEqual([
      ['comm_info_reply', 'error', 'SubshellNotFound'],
      ['execute_reply', 'error', 'SubshellNotFound'],
    ]);
    expect(replies[1]!.content.execution_count).toBe(kernel.executionCount);
    expect(sent.filter(m => m.content.execution_state === 'idle')).toHaveLength(3);
    expect(remote.commMsg).not.toHaveBeenCalled();
    expect(remote.execute).not.toHaveBeenCalled();
  });

  it("handles a subshell's comm messages beside a cell, leaving the cell its parent", async () => {
    const { kernel, remote, sent, create, runCell } = start();
    const id = await create();
    const { cell, done, finish } = await runCell();
    for (const type of ['comm_open', 'comm_msg', 'comm_close']) {
      const msg = message(type, { comm_id: 'c' }, id);
      await kernel.handleMessage(msg);
      const method = type.replace(/_(\w)/, (_, c: string) => c.toUpperCase()) as 'commMsg';
      // The message itself is its parent, in the Worker only.
      expect(remote[method]).toHaveBeenCalledWith(msg, msg);
      expect(kernel.parent).toBe(cell);
      expect(kernel.parentHeader).toBe(cell.header);
    }
    await kernel.handleMessage(message('comm_info_request', {}, id));
    await kernel.handleMessage(message('kernel_info_request', {}, id));
    expect(sent.map(m => m.header.msg_type)).toEqual(
      expect.arrayContaining(['comm_info_reply', 'kernel_info_reply']),
    );
    finish();
    await done;
    const reply = sent.find(m => m.header.msg_type === 'execute_reply')!;
    expect(reply.parent_header).toBe(cell.header);
  });

  it('keeps an interrupt of the running cell when a subshell message arrives', async () => {
    const { kernel, buffer, posted, create, runCell } = start();
    const id = await create();
    const { done, finish } = await runCell();
    const before = posted.length;
    expect(kernel.interrupt()).toBe(isolated);
    await kernel.handleMessage(message('comm_msg', { comm_id: 'c' }, id));
    if (isolated) {
      expect(buffer![0]).toBe(PYODIDE_SIGINT);
      // An awaiting cell sees no signal, so the Worker is told too.
      expect(posted.slice(before)).toContainEqual({ _ganymedeInterrupt: true });
    } else {
      // Not isolated: the caller terminates the Worker instead.
      expect(posted.slice(before)).toEqual([]);
    }
    finish();
    await done;
  });

  it('says busy for the cell again after each idle beside it', async () => {
    const { kernel, sent, create, runCell } = start();
    const id = await create();
    const { cell, done, finish } = await runCell();
    for (const msg of [
      message('comm_msg', { comm_id: 'c' }, id),
      message('kernel_info_request', {}, id),
      message('create_subshell_request', {}, undefined, 'control'),
      message('comm_msg', {}, 'nope'),
    ]) {
      const from = sent.length;
      await kernel.handleMessage(msg);
      const statuses = sent
        .slice(from)
        .filter(m => m.header.msg_type === 'status')
        .map(m => [m.content.execution_state, m.parent_header]);
      expect(statuses).toEqual([
        ['busy', msg.header],
        ['idle', msg.header],
        ['busy', cell.header],
      ]);
    }
    finish();
    await done;
    const from = sent.length;
    await kernel.handleMessage(message('comm_msg', { comm_id: 'c' }, id));
    expect(sent.slice(from).map(m => m.content.execution_state)).toEqual(['busy', 'idle']);
  });

  it("holds a subshell's comm message until Python is ready", async () => {
    const { kernel, remote, create } = start();
    const id = await create();
    let ready!: () => void;
    Object.assign(kernel, { _policyReady: new Promise<void>(resolve => (ready = resolve)) });
    const done = kernel.handleMessage(message('comm_msg', { comm_id: 'c' }, id));
    await Promise.resolve();
    expect(remote.commMsg).not.toHaveBeenCalled();
    ready();
    await done;
    expect(remote.commMsg).toHaveBeenCalled();
  });

  it('tells the Worker about an interrupt only while a cell runs', async () => {
    const { kernel, posted, runCell } = start();
    kernel.interrupt();
    expect(posted).not.toContainEqual({ _ganymedeInterrupt: true });
    const { done, finish } = await runCell();
    kernel.interrupt();
    if (isolated) expect(posted).toContainEqual({ _ganymedeInterrupt: true });
    finish();
    await done;
  });

  it('lists kernel subshells in kernel_info, and a new kernel knows no old one', async () => {
    const { kernel, create } = start();
    expect(await kernel.kernelInfoRequest()).toMatchObject({
      supported_features: expect.arrayContaining(['kernel subshells']),
    });
    const id = await create();
    const restarted = start();
    await restarted.kernel.handleMessage(message('comm_msg', {}, id));
    expect(restarted.remote.commMsg).not.toHaveBeenCalled();
  });
});
