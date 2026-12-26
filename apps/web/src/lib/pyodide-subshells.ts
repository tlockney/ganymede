/**
 * Kernel subshells (JEP 91) for the Pyodide kernel (#1277), main-thread side.
 *
 * Python has one event loop, so a subshell is not a second thread here: a
 * comm message on a known subshell is handled as soon as the Worker's event
 * loop is free, which it is while a cell awaits. Cells never run two at a
 * time: an `execute_request` on a subshell queues like any other.
 */
import type { KernelMessage } from '@jupyterlab/services';

/** The `supported_features` entry that tells clients the kernel has subshells. */
export const SUBSHELL_FEATURE = 'kernel subshells';

/** The Worker message that asks it to end a cell that is awaiting. */
export const PYODIDE_INTERRUPT_KEY = '_ganymedeInterrupt';

export const SUBSHELL_CONTROL_TYPES: ReadonlySet<string> = new Set([
  'create_subshell_request',
  'delete_subshell_request',
  'list_subshell_request',
]);

/** Shell messages that are safe to handle beside a running cell. */
export const SUBSHELL_LIGHT_TYPES: ReadonlySet<string> = new Set([
  'comm_open',
  'comm_msg',
  'comm_close',
  'comm_info_request',
  'kernel_info_request',
]);

/**
 * Whether a message goes straight to the kernel, past the queue that keeps
 * requests behind the running cell. Both queues ask this: JupyterLite's
 * per-kernel lock (`lite.ts`) and the in-app host's (`pyodide-host.ts`).
 */
export function skipsKernelQueue(msg: KernelMessage.IMessage): boolean {
  const type = msg.header.msg_type as string;
  if (SUBSHELL_CONTROL_TYPES.has(type)) return true;
  return Boolean(msg.header.subshell_id) && SUBSHELL_LIGHT_TYPES.has(type);
}
