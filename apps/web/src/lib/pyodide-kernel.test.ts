import type { Contents } from '@jupyterlab/services';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { createPyodideKernel, PYODIDE_KERNEL_SPEC, resolvePyodideAssets } from './pyodide-kernel';

describe('pyodide-kernel', () => {
  beforeEach(() => {
    vi.restoreAllMocks();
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
    });
    expect(fromRoot).toEqual({
      pyodideUrl: 'http://127.0.0.1:4173/pyodide/pyodide-314.0.6/pyodide.mjs',
      lockFileUrl: 'http://127.0.0.1:4173/pyodide/pyodide-314.0.6/pyodide-lock.json?v=12345678',
      pipliteWheelUrl: 'http://127.0.0.1:4173/pyodide/pypi-0.8.7/piplite-0.8.7-py3-none-any.whl',
      pipliteAllJsonUrl: 'http://127.0.0.1:4173/pyodide/pypi-0.8.7/all.json?v=87654321',
    });

    const fromSubpath = resolvePyodideAssets('https://example.com/ganymede/index.html', {
      pyodideUrl: './pyodide/pyodide-314.0.6/pyodide.mjs',
      lockFileUrl: './pyodide/pyodide-314.0.6/pyodide-lock.json?v=12345678',
      pipliteWheelUrl: './pyodide/pypi-0.8.7/piplite-0.8.7-py3-none-any.whl',
      pipliteAllJsonUrl: './pyodide/pypi-0.8.7/all.json?v=87654321',
    });
    expect(fromSubpath.pyodideUrl).toBe(
      'https://example.com/ganymede/pyodide/pyodide-314.0.6/pyodide.mjs',
    );
    expect(fromSubpath.pipliteAllJsonUrl).toBe(
      'https://example.com/ganymede/pyodide/pypi-0.8.7/all.json?v=87654321',
    );
  });

  it('configures local bundled URLs without duplicate pipliteUrls and terminates Worker on dispose', () => {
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

    // Comlink posts an APPLY message calling remote.initialize(remoteOptions).
    const initCall = posted.find(
      msg =>
        typeof msg === 'object' &&
        msg !== null &&
        (msg as { type?: string; path?: string[] }).type === 'APPLY' &&
        (msg as { path?: string[] }).path?.[0] === 'initialize',
    ) as { argumentList?: Array<{ value?: Record<string, unknown> }> } | undefined;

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
    expect(remoteOpts.pipliteUrls).toHaveLength(1);
    expect(remoteOpts.pipliteUrls[0]).toMatch(
      /\/pyodide\/pypi-0\.8\.\d+\/all\.json\?v=[0-9a-f]{8}$/,
    );
    expect(remoteOpts.disablePyPIFallback).toBe(false);
    expect(remoteOpts.browsingContextId).toBe('ctx-123');
    expect(remoteOpts.mountDrive).toBe(true);

    // Disposing before Pyodide loads terminates the Worker cleanly.
    kernel.dispose();
    expect(terminated).toHaveBeenCalledTimes(1);
    expect(kernel.isDisposed).toBe(true);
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
