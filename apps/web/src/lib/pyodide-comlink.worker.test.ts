import { describe, expect, it, vi } from 'vitest';
import {
  PYODIDE_DEBUG_REPLY_KEY,
  PYODIDE_DEBUG_REQUEST_KEY,
  PYODIDE_INSPECTOR_BOOTSTRAP,
} from './pyodide-inspector';
import { PYODIDE_SUBSHELL_BOOTSTRAP } from './pyodide-subshells.worker';

vi.mock('@jupyterlite/pyodide-kernel/lib/comlink.worker', () => {
  class PyodideComlinkKernel {
    _pyodide?: { runPython?: (code: string) => unknown };
    async initGlobals(): Promise<void> {}
  }
  return { PyodideComlinkKernel };
});

describe('pyodide-comlink.worker prototype hooks (#1119)', () => {
  it('installs _ganymede_inspector during initGlobals and replies to debug requests', async () => {
    const posted: unknown[] = [];
    const postSpy = vi.spyOn(globalThis, 'postMessage').mockImplementation(msg => {
      posted.push(msg);
    });

    try {
      const { PyodideComlinkKernel } =
        await import('@jupyterlite/pyodide-kernel/lib/comlink.worker');
      await import('./pyodide-comlink.worker');

      const kernel = new PyodideComlinkKernel() as unknown as {
        _pyodide?: { runPython?: (code: string) => unknown };
        initGlobals: (opts: unknown) => Promise<void>;
      };

      const pyHandler = vi.fn((raw: string) => {
        const req = JSON.parse(raw) as { command: string };
        return JSON.stringify({ success: true, body: { echoed: req.command } });
      });
      const runPython = vi.fn(() => pyHandler);
      kernel._pyodide = { runPython };

      await kernel.initGlobals({ location: '' });
      expect(runPython).toHaveBeenCalledWith(PYODIDE_INSPECTOR_BOOTSTRAP);
      // A comm message beside a cell must keep the cell's parent here too (#1277).
      expect(runPython).toHaveBeenCalledWith(PYODIDE_SUBSHELL_BOOTSTRAP);

      globalThis.dispatchEvent(
        new MessageEvent('message', {
          data: {
            [PYODIDE_DEBUG_REQUEST_KEY]: { id: 7, command: 'inspectVariables', arguments: {} },
          },
        }),
      );

      expect(posted).toEqual([
        {
          [PYODIDE_DEBUG_REPLY_KEY]: {
            id: 7,
            success: true,
            body: { echoed: 'inspectVariables' },
          },
        },
      ]);
    } finally {
      postSpy.mockRestore();
    }
  });
});
