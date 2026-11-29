import type { Contents } from '@jupyterlab/services';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import {
  buildPackagePolicyScript,
  createPyodideKernel,
  PYODIDE_KERNEL_SPEC,
  resolvePyodideAssets,
} from './pyodide-kernel';
import {
  PYODIDE_INSTALL_PACKAGES_LABEL,
  resetPyodideSettingsFallback,
  savePyodideSettings,
} from './pyodide-settings';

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

describe('pyodide-kernel', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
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

    // Disposing before Pyodide loads terminates the Worker cleanly.
    kernel.dispose();
    expect(terminated).toHaveBeenCalledTimes(1);
    expect(kernel.isDisposed).toBe(true);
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
});
