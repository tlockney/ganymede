/**
 * Module worker shim for cross-origin isolated Pyodide kernels (#295, #292).
 *
 * `@jupyterlite/pyodide-kernel` 0.8.7's prebuilt `coincident.worker.js`
 * instantiates `PyodideCoincidentKernel` and binds `initialize` to the
 * coincident RPC proxy at module load, without wiring Pyodide's
 * `setInterruptBuffer`, and `coincident`'s JSON serializer turns binary widget
 * buffers (`Uint8Array` / `ArrayBuffer`) into plain objects. Because ES module
 * evaluation is synchronous, patching `PyodideCoincidentKernel.prototype` here
 * runs before the Worker event loop delivers the first `initialize` message:
 *
 * - `initGlobals`: installs `options.interruptBuffer` via
 *   `pyodide.setInterruptBuffer(...)` right after bootstrap completes so
 *   `SIGINT` (2) interrupts user code without interrupting kernel startup, and
 *   decodes tagged base64 comm buffers arriving from the main thread back to
 *   `Uint8Array` before `pyodide.toPy(...)`.
 * - `sendComm`: encodes outgoing Python comm `buffers` as tagged base64 so
 *   binary widget payloads survive `coincident`'s JSON serialization.
 * - `sendInputRequest`: calls `pyodide.checkInterrupt()` when waking from
 *   stdin so interrupting a cell blocked in `input()` raises
 *   `KeyboardInterrupt` instead of returning an empty string.
 */
import { PyodideCoincidentKernel } from '@jupyterlite/pyodide-kernel/lib/coincident.worker';
import type { IPyodideWorkerKernel } from '@jupyterlite/pyodide-kernel/lib/tokens';
import { decodeCoincidentMessage, encodeCoincidentBuffers } from './coincident-buffers';
import { attachPyodideInspector, type PyodideInspectorRuntime } from './pyodide-inspector';
import {
  attachPyodideSubshells,
  type SubshellPatchablePrototype,
} from './pyodide-subshells.worker';

export interface InterruptibleWorkerOptions extends IPyodideWorkerKernel.IOptions {
  interruptBuffer?: Int32Array;
}

interface PyodideWorkerApi extends PyodideInspectorRuntime {
  setInterruptBuffer?(buffer: Int32Array | undefined): void;
  checkInterrupt?(): void;
  toPy?(value: unknown, options?: unknown): unknown;
}

interface PatchedKernelHost {
  _pyodide?: PyodideWorkerApi;
  formatResult?(value: unknown): unknown;
}

const proto = PyodideCoincidentKernel.prototype as unknown as {
  initGlobals(options: InterruptibleWorkerOptions): Promise<void>;
  sendInputRequest(prompt: string, password: boolean): string | undefined;
  sendComm(
    type: unknown,
    content: unknown,
    metadata: unknown,
    ident: unknown,
    buffers: unknown,
  ): Promise<void>;
};

// Install the variable inspector hook first so `_ganymede_inspector` loads in
// `initGlobals` before `setInterruptBuffer` arms SIGINT (#1119).
attachPyodideInspector(proto);
// Also before `setInterruptBuffer`: comm parents and interrupting an await (#1277).
attachPyodideSubshells(proto as unknown as SubshellPatchablePrototype);

const baseInitGlobals = proto.initGlobals;
proto.initGlobals = async function (this: PatchedKernelHost, options: InterruptibleWorkerOptions) {
  await baseInitGlobals.call(this, options);
  if (options.interruptBuffer && typeof this._pyodide?.setInterruptBuffer === 'function') {
    this._pyodide.setInterruptBuffer(options.interruptBuffer);
  }
  if (typeof this._pyodide?.toPy === 'function') {
    const origToPy = this._pyodide.toPy.bind(this._pyodide);
    this._pyodide.toPy = (value: unknown, toPyOptions?: unknown) => {
      const decoded = decodeCoincidentMessage(value);
      return toPyOptions === undefined ? origToPy(decoded) : origToPy(decoded, toPyOptions);
    };
  }
};

const baseSendComm = proto.sendComm;
proto.sendComm = async function (
  this: PatchedKernelHost,
  type: unknown,
  content: unknown,
  metadata: unknown,
  ident: unknown,
  buffers: unknown,
) {
  const formatted = this.formatResult ? this.formatResult(buffers) : buffers;
  const encoded = encodeCoincidentBuffers(formatted);
  return await baseSendComm.call(this, type, content, metadata, ident, encoded);
};

const baseSendInputRequest = proto.sendInputRequest;
proto.sendInputRequest = function (this: PatchedKernelHost, prompt: string, password: boolean) {
  this._pyodide?.checkInterrupt?.();
  const result = baseSendInputRequest.call(this, prompt, password);
  this._pyodide?.checkInterrupt?.();
  return result;
};
