/**
 * Kernel subshells (JEP 91) for the Pyodide kernel (#1277), Worker side,
 * patched onto either Worker kernel's prototype by the two Worker shims.
 *
 * The prebuilt Workers bind `execute`, `commMsg` and the rest to their
 * instance as the module loads, before a prototype patch, so what those
 * methods call is wrapped instead: `setup` here, and in Python the kernel's
 * `run`, `comm_info` and comm manager.
 *
 * - A comm message entering Python beside a running cell makes itself the
 *   kernel's parent, so the last cell's parent is put back afterwards: what
 *   the cell prints after its `await` is still the cell's.
 * - A cell that is awaiting runs no Python, so `SIGINT` in the interrupt
 *   buffer never fires. The page also posts a message, and the cell's asyncio
 *   task is cancelled and reported as `KeyboardInterrupt`.
 */
import { PYODIDE_INTERRUPT_KEY } from './pyodide-subshells';

/** Returns Python's `interrupt()`: whether there was a cell to cancel. */
export const PYODIDE_SUBSHELL_BOOTSTRAP = `
def _ganymede_setup_subshells():
    import asyncio
    import functools
    import sys
    from pyodide_kernel import kernel_instance as kernel

    cell = {"task": None, "parent": None, "interrupted": False}

    def keeping_cell_parent(handle):
        @functools.wraps(handle)
        def handler(*args, **kwargs):
            try:
                return handle(*args, **kwargs)
            finally:
                # None only before the first cell. Kept after a cell ends:
                # its error is published a turn of the event loop later.
                if cell["parent"] is not None:
                    kernel._parent_header = cell["parent"]

        return handler

    manager = kernel.comm_manager
    for name in ("comm_open", "comm_msg", "comm_close"):
        setattr(manager, name, keeping_cell_parent(getattr(manager, name)))
    kernel.comm_info = keeping_cell_parent(kernel.comm_info)

    def as_keyboard_interrupt(traceback):
        shell = kernel.interpreter
        error = KeyboardInterrupt().with_traceback(traceback)
        shell.showtraceback((KeyboardInterrupt, error, traceback))
        return dict(shell._last_traceback, status="error")

    run_cell = kernel.run

    def run(code):
        # Read here, as the Worker calls: the coroutine starts a turn of the
        # event loop later, and a comm message can get in first.
        cell["parent"] = kernel._parent_header
        return run_in_task(code)

    async def run_in_task(code):
        task = asyncio.current_task()
        cell.update(task=task, interrupted=False)
        try:
            result = await run_cell(code)
        except asyncio.CancelledError as cancelled:
            # Cancelled before IPython ran the cell, in a %pip line.
            if not cell["interrupted"]:
                raise
            result = {"payload": []}
            result.update(as_keyboard_interrupt(cancelled.__traceback__))
        else:
            if cell["interrupted"] and "CancelledError" in result.get("ename", ""):
                result.update(as_keyboard_interrupt(sys.last_value.__traceback__))
        finally:
            cell["task"] = None
            if cell["interrupted"] and hasattr(task, "uncancel"):
                task.uncancel()
        return result

    def interrupt():
        task = cell["task"]
        if task is None or task.done():
            return False
        cell["interrupted"] = True
        task.cancel()
        return True

    kernel.run = run
    return interrupt

_ganymede_interrupt = _ganymede_setup_subshells()
del _ganymede_setup_subshells
_ganymede_interrupt
`;

/** POSIX SIGINT, as `PYODIDE_SIGINT`, which this Worker code cannot import. */
const SIGINT = 2;

export interface SubshellKernelHost {
  _pyodide?: { runPython?(code: string): unknown };
}

export interface SubshellPatchablePrototype {
  initGlobals(options: unknown): Promise<void>;
  /** Every request's first step in the Worker: sets the kernel's parent. */
  setup?(parent: unknown): Promise<void>;
}

export function attachPyodideSubshells(
  proto: SubshellPatchablePrototype,
  scope: Pick<typeof globalThis, 'addEventListener'> = globalThis,
): void {
  let buffer: Int32Array | undefined;
  let interrupt: (() => boolean) | undefined;

  // Takes the `SIGINT` out of the buffer first: left there, it would raise in
  // whatever Python runs next, the cancel itself or a comm handler. A buffer
  // already at 0 means the cell was running Python and got it. With no cell
  // to cancel, it goes back.
  const deliverInterrupt = () => {
    if (!buffer || !interrupt) return;
    if (Atomics.compareExchange(buffer, 0, SIGINT, 0) !== SIGINT) return;
    if (!interrupt()) Atomics.store(buffer, 0, SIGINT);
  };

  const baseInitGlobals = proto.initGlobals;
  proto.initGlobals = async function (this: SubshellKernelHost, options: unknown) {
    await baseInitGlobals.call(this, options);
    buffer = (options as { interruptBuffer?: Int32Array } | undefined)?.interruptBuffer;
    const entry = this._pyodide?.runPython?.(PYODIDE_SUBSHELL_BOOTSTRAP);
    if (typeof entry === 'function') interrupt = entry as () => boolean;
  };

  const baseSetup = proto.setup;
  if (baseSetup) {
    // A comm message posted before the interrupt's own can get here first.
    proto.setup = async function (this: SubshellKernelHost, parent: unknown) {
      deliverInterrupt();
      return await baseSetup.call(this, parent);
    };
  }

  scope.addEventListener('message', (ev: Event) => {
    const data = (ev as MessageEvent).data as Record<string, unknown> | null | undefined;
    if (data?.[PYODIDE_INTERRUPT_KEY]) deliverInterrupt();
  });
}
