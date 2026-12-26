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
 * - A cell that is waiting runs no Python, so `SIGINT` in the interrupt
 *   buffer never fires. The page also posts a message. A cell parked at an
 *   `await` has its asyncio task cancelled. A cell in `time.sleep` or
 *   `run_sync` has its Python stack suspended (JSPI), where a cancel only
 *   lands at the next `await`: the wait itself is cancelled instead. Both
 *   report `KeyboardInterrupt`.
 * - Some other Python (a background task, a comm handler) may take the
 *   signal first. Unless the cell got it, the message still ends the cell.
 */
import { PYODIDE_INTERRUPT_KEY } from './pyodide-subshells';

/**
 * Returns Python's `interrupt(taken)`: `taken` says this side took the signal
 * out of the buffer, so no Python saw it. False when there is nothing it can
 * end.
 */
export const PYODIDE_SUBSHELL_BOOTSTRAP = `
def _ganymede_setup_subshells():
    import asyncio
    import functools
    import signal
    import sys
    from pyodide import ffi, webloop
    from pyodide_kernel import kernel_instance as kernel

    cell = {
        "task": None,
        "parent": None,
        "interrupted": False,
        # The cell's own Python got SIGINT.
        "signalled": False,
        # Raise KeyboardInterrupt when the cell's run_sync returns.
        "stop": False,
    }
    # What each task is suspended on in run_sync, which time.sleep uses.
    waits = {}
    run_sync = ffi.run_sync

    def interruptible_run_sync(awaitable):
        task = asyncio.current_task()
        if task is None or not ffi.can_run_sync():
            return run_sync(awaitable)
        waits[task] = future = asyncio.ensure_future(awaitable)
        try:
            result = run_sync(future)
        except asyncio.CancelledError:
            if not (task is cell["task"] and cell["stop"]):
                raise
        else:
            if not (task is cell["task"] and cell["stop"]):
                return result
        finally:
            waits.pop(task, None)
        cell["stop"] = False
        raise KeyboardInterrupt

    ffi.run_sync = webloop.run_sync = interruptible_run_sync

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
        cell.update(task=task, interrupted=False, signalled=False, stop=False)
        try:
            result = await run_cell(code)
        except asyncio.CancelledError as cancelled:
            # Cancelled before IPython ran the cell, while a package it
            # imports was loading.
            if not cell["interrupted"]:
                raise
            result = {"payload": []}
            result.update(as_keyboard_interrupt(cancelled.__traceback__))
        else:
            if cell["interrupted"] and "CancelledError" in result.get("ename", ""):
                result.update(as_keyboard_interrupt(sys.last_value.__traceback__))
        finally:
            cell["task"] = None
        return result

    def on_sigint(signum, frame):
        caller = frame
        while caller is not None:
            if caller.f_code is run_in_task.__code__:
                cell["signalled"] = True
                break
            caller = caller.f_back
        signal.default_int_handler(signum, frame)

    signal.signal(signal.SIGINT, on_sigint)

    def interrupt(taken):
        task = cell["task"]
        if task is None or task.done():
            return False
        if not taken and cell["signalled"]:
            cell["signalled"] = False
            return True
        if task.get_coro().cr_running:
            # Suspended under run_sync, where a cancel would not be seen.
            future = waits.get(task)
            if future is None:
                return False
            cell.update(interrupted=True, stop=True)
            future.cancel()
        else:
            cell["interrupted"] = True
            task.cancel()
        # Tasks the cancel reached that are themselves in time.sleep.
        for other, future in list(waits.items()):
            if other.cancelling():
                future.cancel()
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
  let interrupt: ((taken: boolean) => boolean) | undefined;
  // `setup` delivered an interrupt whose message is still to come.
  let early = false;

  // Takes the `SIGINT` out of the buffer first: left there, it would raise in
  // whatever Python runs next, the cancel itself or a comm handler. With no
  // cell to end, it goes back. `posted` is the page's message, which ends the
  // cell even when other Python has taken the signal.
  const deliverInterrupt = (posted: boolean) => {
    if (!buffer || !interrupt) return;
    const taken = Atomics.compareExchange(buffer, 0, SIGINT, 0) === SIGINT;
    if (posted && early) {
      early = false;
      if (!taken) return;
    }
    if (!posted && !taken) return;
    const ended = interrupt(taken);
    if (!ended && taken) Atomics.store(buffer, 0, SIGINT);
    if (!posted && ended) early = true;
  };

  const baseInitGlobals = proto.initGlobals;
  proto.initGlobals = async function (this: SubshellKernelHost, options: unknown) {
    await baseInitGlobals.call(this, options);
    buffer = (options as { interruptBuffer?: Int32Array } | undefined)?.interruptBuffer;
    const entry = this._pyodide?.runPython?.(PYODIDE_SUBSHELL_BOOTSTRAP);
    if (typeof entry === 'function') interrupt = entry as (taken: boolean) => boolean;
  };

  const baseSetup = proto.setup;
  if (baseSetup) {
    // A comm message posted before the interrupt's own can get here first.
    proto.setup = async function (this: SubshellKernelHost, parent: unknown) {
      deliverInterrupt(false);
      return await baseSetup.call(this, parent);
    };
  }

  scope.addEventListener('message', (ev: Event) => {
    const data = (ev as MessageEvent).data as Record<string, unknown> | null | undefined;
    if (data?.[PYODIDE_INTERRUPT_KEY]) deliverInterrupt(true);
  });
}
