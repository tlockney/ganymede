import { describe, expect, it, vi } from 'vitest';
import { attachPyodideSubshells, PYODIDE_SUBSHELL_BOOTSTRAP } from './pyodide-subshells.worker';

/** A patched Worker kernel whose Python `interrupt()` reports whether a cell ran. */
async function start(options: { cellRunning: boolean; isolated?: boolean }) {
  const buffer = options.isolated === false ? undefined : new Int32Array(1);
  const interrupt = vi.fn((_taken: boolean) => options.cellRunning);
  const runPython = vi.fn(() => interrupt);
  const setup = vi.fn(async (_parent: unknown) => {});
  const scope = new EventTarget();
  const proto = { initGlobals: async (_options: unknown) => {}, setup, _pyodide: { runPython } };
  attachPyodideSubshells(proto, scope);
  await proto.initGlobals.call(proto, { interruptBuffer: buffer });
  const post = (data: unknown) => scope.dispatchEvent(new MessageEvent('message', { data }));
  return { proto, buffer: buffer!, interrupt, runPython, setup, post };
}

describe('pyodide-subshells.worker (#1277)', () => {
  it('takes SIGINT out of the buffer before cancelling the awaiting cell', async () => {
    const { buffer, interrupt, runPython, post } = await start({ cellRunning: true });
    expect(runPython).toHaveBeenCalledWith(PYODIDE_SUBSHELL_BOOTSTRAP);
    buffer[0] = 2;
    let seen: number | undefined;
    interrupt.mockImplementation(() => {
      seen = buffer[0];
      return true;
    });
    post({ _ganymedeInterrupt: true });
    expect(interrupt).toHaveBeenCalledWith(true);
    expect(seen).toBe(0);
    expect(buffer[0]).toBe(0);
  });

  it('still asks Python when something else there took the signal', async () => {
    const { interrupt, post } = await start({ cellRunning: true });
    post({ other: true });
    expect(interrupt).not.toHaveBeenCalled();
    post({ _ganymedeInterrupt: true });
    expect(interrupt).toHaveBeenCalledExactlyOnceWith(false);
  });

  it('cancels once when a comm message delivered the interrupt first', async () => {
    const { proto, buffer, interrupt, post } = await start({ cellRunning: true });
    buffer[0] = 2;
    await proto.setup.call(proto, {});
    post({ _ganymedeInterrupt: true });
    expect(interrupt).toHaveBeenCalledExactlyOnceWith(true);
    post({ _ganymedeInterrupt: true });
    expect(interrupt).toHaveBeenCalledTimes(2);
  });

  it('does not ask Python when a comm message finds no signal', async () => {
    const { proto, interrupt } = await start({ cellRunning: true });
    await proto.setup.call(proto, {});
    expect(interrupt).not.toHaveBeenCalled();
  });

  it('puts the signal back when no cell is running', async () => {
    const { buffer, post } = await start({ cellRunning: false });
    buffer[0] = 2;
    post({ _ganymedeInterrupt: true });
    expect(buffer[0]).toBe(2);
  });

  it('delivers a pending interrupt before a comm message enters Python', async () => {
    const { proto, buffer, interrupt, setup } = await start({ cellRunning: true });
    buffer[0] = 2;
    await proto.setup.call(proto, {});
    expect(interrupt).toHaveBeenCalledBefore(setup);
    expect(buffer[0]).toBe(0);
  });

  it('does nothing about interrupts without a buffer (Comlink)', async () => {
    const { proto, interrupt, setup, post } = await start({ cellRunning: true, isolated: false });
    post({ _ganymedeInterrupt: true });
    await proto.setup.call(proto, {});
    expect(interrupt).not.toHaveBeenCalled();
    expect(setup).toHaveBeenCalled();
  });
});
