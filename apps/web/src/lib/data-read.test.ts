import { afterEach, describe, expect, it, vi } from 'vitest';
import { ContentsManager, ServerConnection } from '@jupyterlab/services';
import { BrowserStorageDrive } from '@jupyterlite/services';
import localforage from 'localforage';
import { TooLarge, decodeText, parseContentRange, readBytes, readStream } from './data-read';

const stream = (parts: string[], headers: Record<string, string> = {}, status = 200) =>
  new Response(
    new ReadableStream({
      start(c) {
        for (const p of parts) c.enqueue(new TextEncoder().encode(p));
        c.close();
      },
    }),
    { status, headers },
  );

describe('parseContentRange', () => {
  it('parses satisfied byte ranges with known or unknown total', () => {
    expect(parseContentRange('bytes 0-99/100')).toEqual({
      kind: 'range',
      start: 0,
      end: 99,
      total: 100,
    });
    expect(parseContentRange('bytes 0-0/1')).toEqual({
      kind: 'range',
      start: 0,
      end: 0,
      total: 1,
    });
    expect(parseContentRange(' BYTES 0-10/20 ')).toEqual({
      kind: 'range',
      start: 0,
      end: 10,
      total: 20,
    });
    expect(parseContentRange('bytes 0-99/*')).toEqual({
      kind: 'range',
      start: 0,
      end: 99,
    });
  });

  it('parses unsatisfied ranges (416)', () => {
    expect(parseContentRange('bytes */0')).toEqual({ kind: 'unsatisfied', total: 0 });
    expect(parseContentRange('BYTES */123')).toEqual({ kind: 'unsatisfied', total: 123 });
  });

  it('rejects missing, non-bytes, or malformed values', () => {
    for (const raw of [
      null,
      '',
      'items 0-9/10',
      'bytes 5-2/10',
      'bytes 0-10/10',
      'bytes 0-10/5',
      'bytes 0-0/0',
      'bytes 0-10',
      'bytes */-1',
      'bytes 0-1/99999999999999999999',
    ]) {
      expect(parseContentRange(raw), String(raw)).toBeNull();
    }
  });
});

describe('readStream', () => {
  it('reads a small body whole', async () => {
    const r = await readStream(stream(['ab', 'cd']), 100, false);
    expect(new TextDecoder().decode(r.bytes)).toBe('abcd');
    expect(r.truncated).toBe(false);
  });

  it('stops at the cap and says the file was cut', async () => {
    const r = await readStream(stream(['abcd', 'efgh', 'ijkl']), 6, false);
    expect(new TextDecoder().decode(r.bytes)).toBe('abcdef');
    expect(r.truncated).toBe(true);
  });

  it('cancels the transfer after the chunk that crosses the cap, and asks for no more', async () => {
    let pulled = 0;
    let cancelled = false;
    const body = new ReadableStream<Uint8Array>(
      {
        pull(c) {
          pulled++;
          c.enqueue(new TextEncoder().encode('abcd'));
          if (pulled === 5) c.close();
        },
        cancel() {
          cancelled = true;
        },
      },
      { highWaterMark: 0 },
    );
    const r = await readStream(new Response(body), 6, false);
    expect(r.truncated).toBe(true);
    expect(cancelled).toBe(true);
    // Two chunks reach 8 bytes, past 6: the third is never asked for.
    expect(pulled).toBe(2);
  });

  it('is not cut when the body is exactly the cap', async () => {
    const r = await readStream(stream(['abc', 'def']), 6, false);
    expect(r.truncated).toBe(false);
    expect(r.bytes).toHaveLength(6);
  });

  it('refuses a 200 response whose Content-Length exceeds the ceiling', async () => {
    let cancelled = false;
    const body = new ReadableStream<Uint8Array>({
      cancel() {
        cancelled = true;
      },
    });
    const res = new Response(body, {
      status: 200,
      headers: { 'content-length': String(300 * 1024 * 1024) },
    });
    await expect(readStream(res, 1000, false)).rejects.toThrow(/300 MB, over the 256 MB/);
    expect(cancelled).toBe(true);
  });

  it('caps and cancels a 206 stream even if a proxy sends more bytes than requested', async () => {
    let pulled = 0;
    let cancelled = false;
    const body = new ReadableStream<Uint8Array>(
      {
        pull(c) {
          pulled++;
          c.enqueue(new TextEncoder().encode('abcd'));
          if (pulled === 10) c.close();
        },
        cancel() {
          cancelled = true;
        },
      },
      { highWaterMark: 0 },
    );
    const res = new Response(body, {
      status: 206,
      headers: {
        'content-range': 'bytes 0-6/500000000',
        'content-length': String(300 * 1024 * 1024),
      },
    });
    const r = await readStream(res, 6, false);
    expect(decodeText(r.bytes)).toBe('abcdab');
    expect(r.truncated).toBe(true);
    expect(cancelled).toBe(true);
    expect(pulled).toBe(2);
  });

  it('refuses a file past the cap when it can’t be cut', async () => {
    await expect(readStream(stream(['abcd', 'efgh']), 6, true)).rejects.toBeInstanceOf(TooLarge);
    await expect(
      readStream(stream(['x'], { 'content-length': '999999999' }), 6, true),
    ).rejects.toThrow(/over the .* the data view opens/);

    let pulled = 0;
    let cancelled = false;
    const body = new ReadableStream<Uint8Array>(
      {
        pull(c) {
          pulled++;
          c.enqueue(new TextEncoder().encode('abcd'));
          if (pulled === 5) c.close();
        },
        cancel() {
          cancelled = true;
        },
      },
      { highWaterMark: 0 },
    );
    await expect(readStream(new Response(body), 6, true)).rejects.toBeInstanceOf(TooLarge);
    expect(cancelled).toBe(true);
    expect(pulled).toBe(2);
  });
});

describe('decodeText', () => {
  it('drops a UTF-8 BOM', () => {
    expect(decodeText(new TextEncoder().encode('\uFEFFa,é'))).toBe('a,é');
  });
  it('reads UTF-16 by its byte order mark', () => {
    const le = Uint8Array.from([0xff, 0xfe, ...[...'a,é'].flatMap(c => [c.charCodeAt(0), 0])]);
    const be = Uint8Array.from([0xfe, 0xff, ...[...'a,é'].flatMap(c => [0, c.charCodeAt(0)])]);
    expect(decodeText(le)).toBe('a,é');
    expect(decodeText(be)).toBe('a,é');
  });
});

/**
 * JupyterLite's real browser drive, over an in-memory localforage driver
 * (jsdom has no IndexedDB), so the browser backend reads what it stores.
 */
async function browserBackend() {
  const stores = new Map<string, Map<string, unknown>>();
  const driver = {
    _driver: 'memory',
    _support: true,
    _initStorage(options: { storeName: string }) {
      const store = stores.get(options.storeName) ?? new Map<string, unknown>();
      stores.set(options.storeName, store);
      (this as unknown as { _store: Map<string, unknown> })._store = store;
    },
    clear: async () => {},
    getItem: async function (this: { _store: Map<string, unknown> }, key: string) {
      return this._store.get(key) ?? null;
    },
    setItem: async function (this: { _store: Map<string, unknown> }, key: string, v: unknown) {
      this._store.set(key, v);
      return v;
    },
    removeItem: async function (this: { _store: Map<string, unknown> }, key: string) {
      this._store.delete(key);
    },
    length: async function (this: { _store: Map<string, unknown> }) {
      return this._store.size;
    },
    key: async () => null,
    keys: async function (this: { _store: Map<string, unknown> }) {
      return [...this._store.keys()];
    },
    iterate: async function (
      this: { _store: Map<string, unknown> },
      fn: (v: unknown, k: string, n: number) => unknown,
    ) {
      let n = 1;
      for (const [k, v] of this._store) {
        const r = fn(v, k, n++);
        if (r !== undefined) return r;
      }
    },
  };
  const lf = localforage.createInstance({ name: 'test' });
  await localforage.defineDriver(driver as never);
  void lf;
  const drive = new BrowserStorageDrive({
    localforage,
    storageName: 'data-read-test',
    storageDrivers: ['memory'],
  });
  await drive.initialize();
  const contents = new ContentsManager({ defaultDrive: drive });
  return { contents, backend: { config: { kind: 'browser' }, services: { contents } } as never };
}

describe('readBytes in the browser backend', () => {
  it('reads text as stored: accents and characters past U+00FF stay whole', async () => {
    const { contents, backend } = await browserBackend();
    const text = 'name\nGanymède\n日本語 ☃\n';
    await contents.save('a.csv', { type: 'file', format: 'text', content: text });
    const { bytes, truncated } = await readBytes(backend, 'a.csv', 1000);
    expect(decodeText(bytes)).toBe(text);
    expect(truncated).toBe(false);
  });

  it('reads base64 files, and JSON files, as stored', async () => {
    const { contents, backend } = await browserBackend();
    await contents.save('a.parquet', {
      type: 'file',
      format: 'base64',
      content: btoa('PAR1\u0000\u00ff'),
    });
    expect([...(await readBytes(backend, 'a.parquet', 100, true)).bytes]).toEqual([
      0x50, 0x41, 0x52, 0x31, 0, 0xff,
    ]);
    await contents.save('a.json', { type: 'file', format: 'json', content: { moons: ['Io'] } });
    expect(decodeText((await readBytes(backend, 'a.json', 100, true)).bytes)).toBe(
      '{"moons":["Io"]}',
    );
  });

  it('cuts a file past the cap, and refuses to cut a whole-file format', async () => {
    const { contents, backend } = await browserBackend();
    await contents.save('big.csv', { type: 'file', format: 'text', content: 'abcdefghij' });
    const cut = await readBytes(backend, 'big.csv', 4);
    expect(cut.truncated).toBe(true);
    expect(cut.bytes).toHaveLength(4);
    await expect(readBytes(backend, 'big.csv', 4, true)).rejects.toBeInstanceOf(TooLarge);
  });

  it('refuses a file over the 256 MB ceiling before fetching its content', async () => {
    const get = vi.fn(async () => ({ size: 300 * 1024 * 1024 }));
    const backend = { config: { kind: 'browser' }, services: { contents: { get } } } as never;
    await expect(readBytes(backend, 'huge.csv', 1000)).rejects.toThrow(/300 MB, over the 256 MB/);
    expect(get).toHaveBeenCalledTimes(1);
    expect(get).toHaveBeenCalledWith('huge.csv', { content: false });
  });
});

describe('readBytes on a Ganymede backend', () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  /** A Ganymede backend whose contents API says the file is `size` bytes. */
  function ganymede(
    size: number | null | undefined,
    response: Response | (() => Response) = () => new Response('a,b\n1,2\n'),
    extraSettings: Partial<ServerConnection.ISettings> = {},
  ) {
    const get = vi.fn(async () => ({ size }));
    const makeRequest = vi
      .spyOn(ServerConnection, 'makeRequest')
      .mockImplementation(async () => (typeof response === 'function' ? response() : response));
    const serverSettings = { baseUrl: 'http://x/', ...extraSettings };
    const backend = {
      config: { kind: 'ganymede', url: '', token: '' },
      services: { contents: { get }, serverSettings },
    } as never;
    return { get, makeRequest, backend };
  }

  function requestHeaders(makeRequest: ReturnType<typeof vi.spyOn>, call = 0): Headers {
    const init = makeRequest.mock.calls[call]?.[1] as RequestInit | undefined;
    return new Headers(init?.headers);
  }

  it('sends Range: bytes=0-<limit> for partial reads and omits it for whole reads', async () => {
    const partial = ganymede(
      8,
      () =>
        new Response('a,b\n1,2\n', {
          status: 206,
          headers: { 'content-range': 'bytes 0-7/8', 'content-length': '8' },
        }),
    );
    const r1 = await readBytes(partial.backend, 'ok.csv', 1000);
    expect(decodeText(r1.bytes)).toBe('a,b\n1,2\n');
    expect(r1.truncated).toBe(false);
    expect(requestHeaders(partial.makeRequest).get('Range')).toBe('bytes=0-1000');

    vi.restoreAllMocks();
    const whole = ganymede(8, () => new Response('{"ok":1}'));
    const r2 = await readBytes(whole.backend, 'ok.json', 1000, true);
    expect(decodeText(r2.bytes)).toBe('{"ok":1}');
    expect(r2.truncated).toBe(false);
    expect(requestHeaders(whole.makeRequest).has('Range')).toBe(false);
  });

  it('preserves existing headers from settings.init when adding Range', async () => {
    const { makeRequest, backend } = ganymede(
      8,
      () =>
        new Response('a,b\n1,2\n', {
          status: 206,
          headers: { 'content-range': 'bytes 0-7/8' },
        }),
      { init: { headers: { 'X-Custom': '1' } } },
    );
    await readBytes(backend, 'ok.csv', 100);
    const h = requestHeaders(makeRequest);
    expect(h.get('Range')).toBe('bytes=0-100');
    expect(h.get('X-Custom')).toBe('1');
  });

  it('forwards settings.init.signal aborts to the request signal', async () => {
    const caller = new AbortController();
    const reason = new Error('cancelled by caller');
    const get = vi.fn(async () => ({ size: 8 }));
    let seenSignal: AbortSignal | undefined;
    vi.spyOn(ServerConnection, 'makeRequest').mockImplementation(
      (_url, init) =>
        new Promise((_resolve, reject) => {
          seenSignal = init.signal ?? undefined;
          seenSignal?.addEventListener('abort', () => reject(seenSignal?.reason), { once: true });
        }),
    );
    const backend = {
      config: { kind: 'ganymede', url: '', token: '' },
      services: {
        contents: { get },
        serverSettings: { baseUrl: 'http://x/', init: { signal: caller.signal } },
      },
    } as never;

    const pending = readBytes(backend, 'slow.csv', 100);
    await vi.waitFor(() => expect(seenSignal).toBeDefined());
    expect(seenSignal?.aborted).toBe(false);
    caller.abort(reason);
    await expect(pending).rejects.toBe(reason);
    expect(seenSignal?.aborted).toBe(true);
    expect(seenSignal?.reason).toBe(reason);

    // Already-aborted caller signal arrives aborted before makeRequest starts.
    vi.restoreAllMocks();
    const already = new AbortController();
    already.abort(reason);
    const { makeRequest, backend: b2 } = ganymede(8, () => new Response('a'), {
      init: { signal: already.signal },
    });
    await readBytes(b2, 'pre-aborted.csv', 100);
    const init = makeRequest.mock.calls[0]?.[1] as RequestInit;
    expect(init.signal?.aborted).toBe(true);
    expect(init.signal?.reason).toBe(reason);
  });

  it('uses contents.serverSettings when present (kernels: page mode)', async () => {
    const get = vi.fn(async () => ({ size: 4 }));
    const makeRequest = vi
      .spyOn(ServerConnection, 'makeRequest')
      .mockResolvedValue(
        new Response('a,b\n', { status: 206, headers: { 'content-range': 'bytes 0-3/4' } }),
      );
    const realSettings = { baseUrl: 'http://real-server/' };
    const backend = {
      config: { kind: 'ganymede', url: 'http://real-server/', token: '', kernels: 'page' },
      services: {
        contents: { get, serverSettings: realSettings },
        serverSettings: { baseUrl: 'http://fake-page/' },
      },
    } as never;
    await readBytes(backend, 'a.csv', 100);
    expect(makeRequest).toHaveBeenCalledWith(
      'http://real-server/files/a.csv',
      expect.objectContaining({ headers: { Range: 'bytes=0-100' } }),
      realSettings,
    );
  });

  describe('206 Partial Content', () => {
    it('is not truncated when total equals limit exactly', async () => {
      const { backend } = ganymede(
        10,
        () =>
          new Response('0123456789', {
            status: 206,
            headers: { 'content-range': 'bytes 0-9/10', 'content-length': '10' },
          }),
      );
      const r = await readBytes(backend, 'exact.csv', 10);
      expect(decodeText(r.bytes)).toBe('0123456789');
      expect(r.truncated).toBe(false);
    });

    it('slices limit + 1 bytes to limit and marks truncated', async () => {
      const { backend } = ganymede(
        5000,
        () =>
          new Response('0123456789X', {
            status: 206,
            headers: { 'content-range': 'bytes 0-10/5000', 'content-length': '11' },
          }),
      );
      const r = await readBytes(backend, 'big.csv', 10);
      expect(decodeText(r.bytes)).toBe('0123456789');
      expect(r.bytes).toHaveLength(10);
      expect(r.truncated).toBe(true);
    });

    it('marks truncated when Content-Range total exceeds bytes read even without an extra byte', async () => {
      const { backend } = ganymede(
        5000,
        () =>
          new Response('0123456789', {
            status: 206,
            headers: { 'content-range': 'bytes 0-9/5000', 'content-length': '10' },
          }),
      );
      const r = await readBytes(backend, 'capped.csv', 10);
      expect(decodeText(r.bytes)).toBe('0123456789');
      expect(r.truncated).toBe(true);
    });

    it('still detects truncation from limit + 1 bytes when Content-Range is missing or unknown', async () => {
      const noHeader = ganymede(5000, () => new Response('0123456789X', { status: 206 }));
      const r1 = await readBytes(noHeader.backend, 'cors.csv', 10);
      expect(decodeText(r1.bytes)).toBe('0123456789');
      expect(r1.truncated).toBe(true);

      vi.restoreAllMocks();
      const unknownTotal = ganymede(
        5000,
        () =>
          new Response('0123456789X', {
            status: 206,
            headers: { 'content-range': 'bytes 0-10/*' },
          }),
      );
      const r2 = await readBytes(unknownTotal.backend, 'star.csv', 10);
      expect(decodeText(r2.bytes)).toBe('0123456789');
      expect(r2.truncated).toBe(true);
    });

    it('previews files over 256 MB via 206 without throwing TooLarge', async () => {
      const size = 500 * 1024 * 1024;
      const { makeRequest, backend } = ganymede(
        size,
        () =>
          new Response('a,b\n1,2\n3,4\n', {
            status: 206,
            headers: { 'content-range': `bytes 0-10/${size}`, 'content-length': '11' },
          }),
      );
      const r = await readBytes(backend, 'huge.csv', 10);
      expect(decodeText(r.bytes)).toBe('a,b\n1,2\n3,');
      expect(r.truncated).toBe(true);
      expect(requestHeaders(makeRequest).get('Range')).toBe('bytes=0-10');
    });

    it('bounds and cancels a buggy 206 response that streams more than requested', async () => {
      let pulled = 0;
      let cancelled = false;
      const body = new ReadableStream<Uint8Array>(
        {
          pull(c) {
            pulled++;
            c.enqueue(new TextEncoder().encode('abcd'));
            if (pulled === 10) c.close();
          },
          cancel() {
            cancelled = true;
          },
        },
        { highWaterMark: 0 },
      );
      const { makeRequest, backend } = ganymede(
        5000,
        () =>
          new Response(body, {
            status: 206,
            headers: { 'content-range': 'bytes 0-6/5000' },
          }),
      );
      const r = await readBytes(backend, 'buggy.csv', 6);
      expect(decodeText(r.bytes)).toBe('abcdab');
      expect(r.truncated).toBe(true);
      expect(cancelled).toBe(true);
      expect(pulled).toBe(2);
      const init = makeRequest.mock.calls[0]?.[1] as RequestInit;
      expect(init.signal?.aborted).toBe(true);
    });

    it('rejects a 206 response whose Content-Range does not start at byte 0', async () => {
      let cancelled = false;
      const body = new ReadableStream<Uint8Array>({
        cancel() {
          cancelled = true;
        },
      });
      const { makeRequest, backend } = ganymede(
        100,
        () =>
          new Response(body, {
            status: 206,
            headers: { 'content-range': 'bytes 10-20/100' },
          }),
      );
      await expect(readBytes(backend, 'offset.csv', 10)).rejects.toThrow(/unexpected byte range/);
      expect(cancelled).toBe(true);
      const init = makeRequest.mock.calls[0]?.[1] as RequestInit;
      expect(init.signal?.aborted).toBe(true);
    });

    it('rejects a 206 response with malformed, non-bytes, or unsatisfied Content-Range', async () => {
      for (const header of ['items 0-9/10', 'bytes 10-5/100', 'bytes */100', '']) {
        vi.restoreAllMocks();
        let cancelled = false;
        const body = new ReadableStream<Uint8Array>({
          cancel() {
            cancelled = true;
          },
        });
        const { makeRequest, backend } = ganymede(
          100,
          () =>
            new Response(body, {
              status: 206,
              headers: { 'content-range': header },
            }),
        );
        await expect(readBytes(backend, 'bad-range.csv', 10), header).rejects.toThrow(
          /unexpected byte range/,
        );
        expect(cancelled, header).toBe(true);
        const init = makeRequest.mock.calls[0]?.[1] as RequestInit;
        expect(init.signal?.aborted, header).toBe(true);
      }
    });

    it('handles an unsolicited 206 on whole reads: accepts complete, rejects partial or oversized', async () => {
      const complete = ganymede(
        4,
        () =>
          new Response('abcd', {
            status: 206,
            headers: { 'content-range': 'bytes 0-3/4', 'content-length': '4' },
          }),
      );
      const ok = await readBytes(complete.backend, 'a.json', 10, true);
      expect(decodeText(ok.bytes)).toBe('abcd');
      expect(ok.truncated).toBe(false);

      vi.restoreAllMocks();
      const partial = ganymede(
        8,
        () =>
          new Response('abcd', {
            status: 206,
            headers: { 'content-range': 'bytes 0-3/8', 'content-length': '4' },
          }),
      );
      await expect(readBytes(partial.backend, 'a.json', 10, true)).rejects.toThrow(
        /only part of the file/,
      );

      vi.restoreAllMocks();
      let cancelled = false;
      const oversizedBody = new ReadableStream<Uint8Array>({
        cancel() {
          cancelled = true;
        },
      });
      const oversized = ganymede(
        4,
        () =>
          new Response(oversizedBody, {
            status: 206,
            headers: { 'content-range': 'bytes 0-3/20', 'content-length': '4' },
          }),
      );
      await expect(readBytes(oversized.backend, 'a.json', 6, true)).rejects.toBeInstanceOf(
        TooLarge,
      );
      expect(cancelled).toBe(true);
      const init = oversized.makeRequest.mock.calls[0]?.[1] as RequestInit;
      expect(init.signal?.aborted).toBe(true);

      vi.restoreAllMocks();
      const missingHeader = ganymede(4, () => new Response('abcd', { status: 206 }));
      await expect(readBytes(missingHeader.backend, 'a.json', 10, true)).rejects.toThrow(
        /only part of the file/,
      );
    });
  });

  describe('200 OK fallback (server ignores Range)', () => {
    it('streams up to limit, cancels the reader, and aborts the request', async () => {
      let pulled = 0;
      let cancelled = false;
      const body = new ReadableStream<Uint8Array>(
        {
          pull(c) {
            pulled++;
            c.enqueue(new TextEncoder().encode('abcd'));
            if (pulled === 10) c.close();
          },
          cancel() {
            cancelled = true;
          },
        },
        { highWaterMark: 0 },
      );
      const { makeRequest, backend } = ganymede(40, () => new Response(body, { status: 200 }));
      const r = await readBytes(backend, 'fallback.csv', 6);
      expect(decodeText(r.bytes)).toBe('abcdab');
      expect(r.truncated).toBe(true);
      expect(cancelled).toBe(true);
      expect(pulled).toBe(2);
      expect(requestHeaders(makeRequest).get('Range')).toBe('bytes=0-6');
      const init = makeRequest.mock.calls[0]?.[1] as RequestInit;
      expect(init.signal?.aborted).toBe(true);
    });

    it('rejects a 200 fallback over the 256 MB ceiling on Content-Length', async () => {
      let cancelled = false;
      const body = new ReadableStream<Uint8Array>({
        cancel() {
          cancelled = true;
        },
      });
      const size = 300 * 1024 * 1024;
      const { makeRequest, backend } = ganymede(
        size,
        () =>
          new Response(body, {
            status: 200,
            headers: { 'content-length': String(size) },
          }),
      );
      await expect(readBytes(backend, 'huge.csv', 1000)).rejects.toThrow(/300 MB, over the 256 MB/);
      expect(cancelled).toBe(true);
      const init = makeRequest.mock.calls[0]?.[1] as RequestInit;
      expect(init.signal?.aborted).toBe(true);
    });

    it('enforces TooLarge on whole reads when the response exceeds the limit', async () => {
      const { makeRequest, backend } = ganymede(4, () => stream(['abcd', 'efgh']));
      await expect(readBytes(backend, 'grew.json', 6, true)).rejects.toBeInstanceOf(TooLarge);
      const init = makeRequest.mock.calls[0]?.[1] as RequestInit;
      expect(init.signal?.aborted).toBe(true);
    });
  });

  describe('416 Range Not Satisfiable and empty files', () => {
    it('omits Range when the contents API already reports size 0', async () => {
      const { makeRequest, backend } = ganymede(0, () => new Response('', { status: 200 }));
      const r = await readBytes(backend, 'empty.csv', 1000);
      expect(r.bytes).toHaveLength(0);
      expect(r.truncated).toBe(false);
      expect(requestHeaders(makeRequest).has('Range')).toBe(false);
    });

    it('returns empty bytes on 416 with Content-Range: bytes */0', async () => {
      const { makeRequest, backend } = ganymede(
        null,
        () =>
          new Response(null, {
            status: 416,
            headers: { 'content-range': 'bytes */0' },
          }),
      );
      const r = await readBytes(backend, 'empty.csv', 1000);
      expect(r.bytes).toHaveLength(0);
      expect(r.truncated).toBe(false);
      expect(requestHeaders(makeRequest).get('Range')).toBe('bytes=0-1000');
    });

    it('throws on 416 with a non-zero total or missing Content-Range', async () => {
      const nonZero = ganymede(
        100,
        () =>
          new Response(null, {
            status: 416,
            headers: { 'content-range': 'bytes */100' },
          }),
      );
      await expect(readBytes(nonZero.backend, 'bad.csv', 1000)).rejects.toThrow(/416/);

      vi.restoreAllMocks();
      const missing = ganymede(100, () => new Response(null, { status: 416 }));
      await expect(readBytes(missing.backend, 'bad.csv', 1000)).rejects.toThrow(/416/);
    });
  });

  describe('whole-file ceilings', () => {
    it('refuses a whole-file format over its own cap before fetching', async () => {
      const { get, makeRequest, backend } = ganymede(20 * 1024 * 1024);
      await expect(readBytes(backend, 'a.json', 16 * 1024 * 1024, true)).rejects.toBeInstanceOf(
        TooLarge,
      );
      expect(get).toHaveBeenCalledWith('a.json', { content: false });
      expect(makeRequest).not.toHaveBeenCalled();
    });

    it('refuses a whole-file read over MAX_FILE_BYTES before fetching even with a larger limit', async () => {
      const { makeRequest, backend } = ganymede(300 * 1024 * 1024);
      await expect(readBytes(backend, 'huge.bin', 512 * 1024 * 1024, true)).rejects.toThrow(
        /300 MB, over the 256 MB/,
      );
      expect(makeRequest).not.toHaveBeenCalled();
    });
  });
});
