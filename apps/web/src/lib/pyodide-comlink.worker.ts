/**
 * Module worker shim for non-cross-origin-isolated Pyodide kernels (#1119).
 *
 * `@jupyterlite/pyodide-kernel`'s prebuilt `comlink.worker.js` instantiates
 * `PyodideComlinkKernel` and exposes it with Comlink at module load. Patching
 * `PyodideComlinkKernel.prototype.initGlobals` synchronously here installs the
 * read-only `_ganymede_inspector` module before the first `initialize` message
 * arrives, and answers `{ _ganymedeDebugRequest }` messages out of band without
 * colliding with Comlink's RPC envelope.
 */
import { PyodideComlinkKernel } from '@jupyterlite/pyodide-kernel/lib/comlink.worker';
import { attachPyodideInspector } from './pyodide-inspector';
import {
  attachPyodideSubshells,
  type SubshellPatchablePrototype,
} from './pyodide-subshells.worker';

const proto = PyodideComlinkKernel.prototype as unknown as {
  initGlobals(options: unknown): Promise<void>;
};

attachPyodideInspector(proto);
// Comm messages beside a running cell keep its output its own (#1277). This
// Worker has no interrupt buffer: an interrupt terminates it.
attachPyodideSubshells(proto as unknown as SubshellPatchablePrototype);
