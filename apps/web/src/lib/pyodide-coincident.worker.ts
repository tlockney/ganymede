/**
 * Module worker shim for cross-origin isolated Pyodide kernels (#295).
 *
 * `@jupyterlite/pyodide-kernel` 0.8.7's prebuilt `coincident.worker.js`
 * instantiates `PyodideCoincidentKernel` and binds `initialize` to the
 * coincident RPC proxy at module load, without wiring Pyodide's
 * `setInterruptBuffer`. Because ES module evaluation is synchronous, patching
 * `PyodideCoincidentKernel.prototype` here runs before the Worker event loop
 * delivers the first `initialize` message:
 *
 * - `initGlobals`: installs `options.interruptBuffer` via
 *   `pyodide.setInterruptBuffer(...)` right after bootstrap completes so
 *   `SIGINT` (2) interrupts user code without interrupting kernel startup.
 * - `sendInputRequest`: calls `pyodide.checkInterrupt()` when waking from
 *   stdin so interrupting a cell blocked in `input()` raises
 *   `KeyboardInterrupt` instead of returning an empty string.
 */
import { PyodideCoincidentKernel } from '@jupyterlite/pyodide-kernel/lib/coincident.worker';
import type { IPyodideWorkerKernel } from '@jupyterlite/pyodide-kernel/lib/tokens';

export interface InterruptibleWorkerOptions extends IPyodideWorkerKernel.IOptions {
  interruptBuffer?: Int32Array;
}

interface PyodideInterruptApi {
  setInterruptBuffer?(buffer: Int32Array | undefined): void;
  checkInterrupt?(): void;
}

interface PatchedKernelHost {
  _pyodide?: PyodideInterruptApi;
}

const proto = PyodideCoincidentKernel.prototype as unknown as {
  initGlobals(options: InterruptibleWorkerOptions): Promise<void>;
  sendInputRequest(prompt: string, password: boolean): string | undefined;
};

const baseInitGlobals = proto.initGlobals;
proto.initGlobals = async function (this: PatchedKernelHost, options: InterruptibleWorkerOptions) {
  await baseInitGlobals.call(this, options);
  if (options.interruptBuffer && typeof this._pyodide?.setInterruptBuffer === 'function') {
    this._pyodide.setInterruptBuffer(options.interruptBuffer);
  }
};

const baseSendInputRequest = proto.sendInputRequest;
proto.sendInputRequest = function (this: PatchedKernelHost, prompt: string, password: boolean) {
  this._pyodide?.checkInterrupt?.();
  const result = baseSendInputRequest.call(this, prompt, password);
  this._pyodide?.checkInterrupt?.();
  return result;
};
