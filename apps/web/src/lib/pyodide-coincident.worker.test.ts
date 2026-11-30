import { describe, expect, it, vi } from 'vitest';
import { decodeCoincidentBuffers, encodeCoincidentMessage } from './coincident-buffers';

const sendCommCalls: Array<{
  type: unknown;
  content: unknown;
  metadata: unknown;
  ident: unknown;
  buffers: unknown;
}> = [];

vi.mock('@jupyterlite/pyodide-kernel/lib/coincident.worker', () => {
  class PyodideCoincidentKernel {
    _pyodide?: {
      setInterruptBuffer?: (buf: Int32Array | undefined) => void;
      checkInterrupt?: () => void;
      toPy?: (value: unknown, options?: unknown) => unknown;
    };
    formatResult(value: unknown): unknown {
      return value;
    }
    async initGlobals(): Promise<void> {}
    sendInputRequest(prompt: string): string | undefined {
      return `reply:${prompt}`;
    }
    async sendComm(
      type: unknown,
      content: unknown,
      metadata: unknown,
      ident: unknown,
      buffers: unknown,
    ): Promise<void> {
      sendCommCalls.push({ type, content, metadata, ident, buffers });
    }
  }
  return { PyodideCoincidentKernel };
});

describe('pyodide-coincident.worker prototype hooks (#292, #295)', () => {
  it('installs interruptBuffer, decodes incoming binary comm buffers before pyodide.toPy, encodes outgoing comm buffers, and checks interrupts around stdin', async () => {
    const { PyodideCoincidentKernel } =
      await import('@jupyterlite/pyodide-kernel/lib/coincident.worker');
    // Loading our worker shim patches `PyodideCoincidentKernel.prototype` synchronously.
    await import('./pyodide-coincident.worker');

    const kernel = new PyodideCoincidentKernel() as unknown as {
      _pyodide: {
        setInterruptBuffer: ReturnType<typeof vi.fn>;
        checkInterrupt: ReturnType<typeof vi.fn>;
        toPy: (value: unknown, options?: unknown) => unknown;
      };
      initGlobals: (opts: { interruptBuffer?: Int32Array }) => Promise<void>;
      sendComm: (
        type: unknown,
        content: unknown,
        metadata: unknown,
        ident: unknown,
        buffers: unknown,
      ) => Promise<void>;
      sendInputRequest: (prompt: string, password: boolean) => string | undefined;
    };

    const toPyReceived: Array<{ value: unknown; options: unknown }> = [];
    const origToPy = vi.fn((value: unknown, options?: unknown) => {
      toPyReceived.push({ value, options });
      return value;
    });
    const setInterruptBuffer = vi.fn();
    const checkInterrupt = vi.fn();
    kernel._pyodide = {
      setInterruptBuffer,
      checkInterrupt,
      toPy: origToPy,
    };

    const buf = new Int32Array(new SharedArrayBuffer(4));
    await kernel.initGlobals({ interruptBuffer: buf });
    expect(setInterruptBuffer).toHaveBeenCalledWith(buf);

    // Incoming UI -> Python binary comm_msg serialized across coincident's JSON boundary.
    const rawBytes = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x00, 0xff, 0x2a]);
    const incomingWire = JSON.parse(
      JSON.stringify(
        encodeCoincidentMessage({
          header: { msg_id: 'm1', msg_type: 'comm_msg' },
          content: { comm_id: 'c1', data: { state: {} } },
          buffers: [rawBytes],
        }),
      ),
    );
    kernel._pyodide.toPy(incomingWire, { depth: 3 });
    expect(origToPy).toHaveBeenCalledTimes(1);
    const passedToPy = toPyReceived[0]!.value as { buffers: unknown[] };
    expect(passedToPy.buffers).toHaveLength(1);
    expect(passedToPy.buffers[0]).toBeInstanceOf(Uint8Array);
    expect([...(passedToPy.buffers[0] as Uint8Array)]).toEqual([...rawBytes]);
    expect(toPyReceived[0]!.options).toEqual({ depth: 3 });

    // Outgoing Python -> UI binary comm buffers are base64-tagged so JSON survives.
    sendCommCalls.length = 0;
    const outBytes = new Uint8Array([1, 2, 3, 254, 255]);
    await kernel.sendComm('comm_msg', { comm_id: 'c1' }, {}, [], [outBytes]);
    expect(sendCommCalls).toHaveLength(1);
    const serializedOut = JSON.parse(JSON.stringify(sendCommCalls[0]!.buffers));
    const decodedOut = decodeCoincidentBuffers(serializedOut) as unknown[];
    expect(decodedOut).toHaveLength(1);
    expect(decodedOut[0]).toBeInstanceOf(Uint8Array);
    expect([...(decodedOut[0] as Uint8Array)]).toEqual([...outBytes]);

    // Stdin checks interrupts before and after waking from synchronous input.
    const stdinResult = kernel.sendInputRequest('Prompt: ', false);
    expect(stdinResult).toBe('reply:Prompt: ');
    expect(checkInterrupt).toHaveBeenCalledTimes(2);
  });
});
