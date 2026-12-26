import { type Contents, KernelMessage } from '@jupyterlab/services';
import { describe, expect, it, vi } from 'vitest';
import {
  decodeCoincidentBuffers,
  decodeCoincidentMessage,
  encodeCoincidentBuffers,
  encodeCoincidentMessage,
} from './coincident-buffers';
import { type HostChannel, makeHostContentsManager, startPyodideHostKernel } from './pyodide-host';
import { type GanymedePyodideKernel, wrapDriveContents } from './pyodide-kernel';
import { UNISOLATED_INTERRUPT_REASON } from './state-reset';

type SentEvent = { channel: HostChannel; msg: KernelMessage.IMessage };

interface FakePyodideKernel {
  id: string;
  name: string;
  isReady: boolean;
  isDisposed: boolean;
  executionCount: number;
  ready: Promise<void>;
  resolveReady: () => void;
  rejectReady: (err: Error) => void;
  kernelInfoRequest: ReturnType<typeof vi.fn>;
  commInfoRequest: ReturnType<typeof vi.fn>;
  handleMessage: ReturnType<typeof vi.fn>;
  inputReply: ReturnType<typeof vi.fn>;
  interrupt: ReturnType<typeof vi.fn>;
  terminateWorker: ReturnType<typeof vi.fn>;
  dispose: ReturnType<typeof vi.fn>;
  sendMessage: (msg: KernelMessage.IMessage) => void;
  options: Record<string, unknown>;
}

function makeFakeFactory(options: { canInterrupt?: boolean } = {}) {
  const created: FakePyodideKernel[] = [];
  const createKernel = vi.fn((opts: Record<string, unknown>) => {
    let resolveReady!: () => void;
    let rejectReady!: (err: Error) => void;
    const ready = new Promise<void>((res, rej) => {
      resolveReady = res;
      rejectReady = rej;
    });
    ready.catch(() => {});
    const sendMessage = opts.sendMessage as (msg: KernelMessage.IMessage) => void;
    const fake: FakePyodideKernel = {
      id: opts.id as string,
      name: opts.name as string,
      isReady: false,
      isDisposed: false,
      executionCount: 0,
      ready,
      resolveReady() {
        fake.isReady = true;
        resolveReady();
      },
      rejectReady(err: Error) {
        rejectReady(err);
      },
      kernelInfoRequest: vi.fn(async () => ({
        status: 'ok',
        protocol_version: '5.3',
        implementation: 'pyodide',
        implementation_version: '0.1.0',
        language_info: { name: 'python', version: '3.14' },
        banner: 'Pyodide',
        help_links: [],
      })),
      commInfoRequest: vi.fn(async () => ({ status: 'ok', comms: {} })),
      handleMessage: vi.fn(async (msg: KernelMessage.IMessage) => {
        sendMessage(
          KernelMessage.createMessage({
            channel: 'iopub',
            msgType: 'status',
            session: msg.header.session,
            parentHeader: msg.header,
            content: { execution_state: 'busy' },
          }),
        );
        sendMessage({
          channel: 'shell',
          header: {
            msg_id: crypto.randomUUID(),
            msg_type: 'execute_reply',
            session: msg.header.session,
            username: '',
            date: '',
            version: '5.3',
          },
          parent_header: msg.header,
          metadata: {},
          content: {
            status: 'ok',
            execution_count: ++fake.executionCount,
            payload: [],
            user_expressions: {},
          },
        } as KernelMessage.IMessage);
        sendMessage(
          KernelMessage.createMessage({
            channel: 'iopub',
            msgType: 'status',
            session: msg.header.session,
            parentHeader: msg.header,
            content: { execution_state: 'idle' },
          }),
        );
      }),
      inputReply: vi.fn(async () => {}),
      interrupt: vi.fn(() => options.canInterrupt ?? true),
      terminateWorker: vi.fn(),
      dispose: vi.fn(() => {
        fake.isDisposed = true;
      }),
      sendMessage,
      options: opts,
    };
    created.push(fake);
    return fake as unknown as GanymedePyodideKernel;
  });
  return { createKernel, created };
}

function req(
  channel: 'shell' | 'control' | 'stdin',
  msgType: string,
  content: Record<string, unknown> = {},
  id: string = crypto.randomUUID(),
): KernelMessage.IMessage {
  return {
    channel,
    header: {
      msg_id: id,
      msg_type: msgType as KernelMessage.MessageType,
      session: 'sess-1',
      username: '',
      date: '',
      version: '5.3',
    },
    parent_header: {},
    metadata: {},
    content,
  } as KernelMessage.IMessage;
}

describe('coincident binary buffer helpers', () => {
  it('round-trips Uint8Array and ArrayBuffer buffers through JSON serialization', () => {
    const pngHead = new Uint8Array([137, 80, 78, 71, 13, 10, 26, 10]);
    const slice = new Uint8Array([99, 1, 2, 3, 99]).subarray(1, 4);
    const raw = new Uint8Array([255, 0, 128]).buffer;

    const encoded = encodeCoincidentBuffers([pngHead, slice, raw]);
    const overJson = JSON.parse(JSON.stringify(encoded));
    const decoded = decodeCoincidentBuffers(overJson) as Uint8Array[];

    expect(decoded).toHaveLength(3);
    expect([...decoded[0]!]).toEqual([137, 80, 78, 71, 13, 10, 26, 10]);
    expect([...decoded[1]!]).toEqual([1, 2, 3]);
    expect([...decoded[2]!]).toEqual([255, 0, 128]);

    const msg = { type: 'comm_msg', content: { comm_id: 'c1' }, buffers: [pngHead] };
    const rt = decodeCoincidentMessage(JSON.parse(JSON.stringify(encodeCoincidentMessage(msg))));
    expect([...(rt.buffers![0] as Uint8Array)]).toEqual([137, 80, 78, 71, 13, 10, 26, 10]);
  });
});

describe('wrapDriveContents and makeHostContentsManager', () => {
  it('fills empty text content for mknod file saves and normalizes json file format', async () => {
    const save = vi.fn(async () => ({}) as Contents.IModel);
    const wrapped = wrapDriveContents({ save } as unknown as Contents.IManager);

    await wrapped.save('notes.txt', { type: 'file' });
    expect(save).toHaveBeenLastCalledWith('notes.txt', {
      type: 'file',
      content: '',
      format: 'text',
    });

    await wrapped.save('data.json', {
      type: 'file',
      format: 'json',
      content: { a: 1 },
    });
    expect(save).toHaveBeenLastCalledWith('data.json', {
      type: 'file',
      format: 'text',
      content: '{"a":1}',
    });

    await wrapped.save('img.bin', {
      type: 'file',
      format: 'base64',
      content: 'AQI=',
    });
    expect(save).toHaveBeenLastCalledWith('img.bin', {
      type: 'file',
      format: 'base64',
      content: 'AQI=',
    });
  });

  it('builds confined ContentsManager with credentials: omit, token header, and root chroot (#292, #557)', async () => {
    const baseModel = {
      created: '2026-11-30T00:00:00Z',
      last_modified: '2026-11-30T00:00:00Z',
      mimetype: null,
      writable: true,
    };
    const requestUrl = (input: RequestInfo | URL): string =>
      typeof input === 'string' ? input : input instanceof URL ? input.href : input.url;
    const fetchSpy = vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
      const url = requestUrl(input);
      const method = init?.method ?? (input instanceof Request ? input.method : 'GET');
      if (method === 'POST') {
        return new Response(
          JSON.stringify({
            ...baseModel,
            name: 'Untitled Folder',
            path: 'Users/alice/trips/Untitled Folder',
            type: 'directory',
            format: 'json',
            content: [],
          }),
          { status: 201, headers: { 'content-type': 'application/json' } },
        );
      }
      if (new URL(url).pathname === '/api/contents/Users/alice/trips') {
        return new Response(
          JSON.stringify({
            ...baseModel,
            name: 'trips',
            path: 'Users/alice/trips',
            type: 'directory',
            format: 'json',
            content: [
              {
                ...baseModel,
                name: 'hello.txt',
                path: 'Users/alice/trips/hello.txt',
                type: 'file',
                format: null,
                content: null,
              },
            ],
          }),
          { status: 200, headers: { 'content-type': 'application/json' } },
        );
      }
      return new Response(
        JSON.stringify({
          ...baseModel,
          name: 'secret.txt',
          path: 'Users/alice/trips/Users/alice/trips-other/secret.txt',
          type: 'file',
          format: 'text',
          content: '',
        }),
        { status: 200, headers: { 'content-type': 'application/json' } },
      );
    });

    const mgr = makeHostContentsManager(
      { baseUrl: 'http://127.0.0.1:8888/', token: 'secret-token' },
      'Users/alice/trips',
      fetchSpy as unknown as typeof globalThis.fetch,
    );
    expect(mgr.serverSettings.baseUrl).toBe('http://127.0.0.1:8888/');
    expect(mgr.serverSettings.token).toBe('secret-token');
    expect(mgr.serverSettings.appendToken).toBe(false);
    expect(mgr.serverSettings.init.credentials).toBe('omit');

    // Empty / invalid roots are refused so macOS `/` or iOS unmounted roots are never exposed.
    for (const badRoot of [
      undefined,
      '',
      '/',
      '/Users/alice',
      'Users/alice/',
      '../etc',
      'Users/../etc',
      'drive%3afoo',
    ]) {
      expect(() =>
        makeHostContentsManager({ baseUrl: 'http://127.0.0.1:8888/', token: 'tok' }, badRoot),
      ).toThrow();
    }

    // DriveFS root `''` maps to `Users/alice/trips` and strips root prefix from returned model paths.
    const dirModel = await mgr.get('');
    expect(fetchSpy).toHaveBeenCalledTimes(1);
    expect(new URL(requestUrl(fetchSpy.mock.calls[0]![0])).pathname).toBe(
      '/api/contents/Users/alice/trips',
    );
    expect(dirModel.path).toBe('');
    expect((dirModel.content as Contents.IModel[])[0]!.path).toBe('hello.txt');

    // newUntitled returns relative path so DriveContentsProcessor.mknod can rename inside the chroot.
    const created = await mgr.newUntitled({ path: '', type: 'directory' });
    expect(created.path).toBe('Untitled Folder');

    // Accessing a sibling-like path under `/drive` stays strictly inside `Users/alice/trips/`.
    fetchSpy.mockClear();
    await mgr.get('/Users/alice/trips-other/secret.txt');
    expect(new URL(requestUrl(fetchSpy.mock.calls[0]![0])).pathname).toBe(
      '/api/contents/Users/alice/trips/Users/alice/trips-other/secret.txt',
    );
  });

  it('rejects traversal, encoded traversal, control bytes, drive prefixes, and root deletion with zero HTTP requests', async () => {
    const fetchSpy = vi.fn(async () => new Response('{}', { status: 200 }));
    const mgr = makeHostContentsManager(
      { baseUrl: 'http://127.0.0.1:8888/', token: 'secret-token' },
      'Users/alice/trips',
      fetchSpy as unknown as typeof globalThis.fetch,
    );

    const badPaths = [
      '../kernels',
      '/../kernels',
      'a/../../kernels',
      './secret.txt',
      'sub/.',
      '%2e%2e/kernels',
      '%2E%2E/kernels',
      'a/%2e/b',
      'a%2fb',
      'a%5cb',
      'a\\b',
      'a\0b',
      'a\nb',
      '//api/kernels',
      'a//b',
      'drive:../kernels',
      'drive%3afoo',
      'drive%3Afoo',
      'C:foo.txt',
      'http://evil.example/x',
    ];

    for (const bad of badPaths) {
      await expect(mgr.get(bad)).rejects.toThrow();
      await expect(mgr.save(bad, { type: 'file', content: 'x', format: 'text' })).rejects.toThrow();
      await expect(mgr.delete(bad)).rejects.toThrow();
      await expect(mgr.newUntitled({ path: bad, type: 'file' })).rejects.toThrow();
      await expect(mgr.rename('ok.txt', bad)).rejects.toThrow();
      await expect(mgr.rename(bad, 'ok.txt')).rejects.toThrow();
      await expect(mgr.copy(bad, '')).rejects.toThrow();
      await expect(mgr.copy('ok.txt', bad)).rejects.toThrow();
      await expect(mgr.createCheckpoint(bad)).rejects.toThrow();
      await expect(mgr.listCheckpoints(bad)).rejects.toThrow();
      await expect(mgr.restoreCheckpoint(bad, 'cp1')).rejects.toThrow();
      await expect(mgr.deleteCheckpoint(bad, 'cp1')).rejects.toThrow();
    }

    // Cannot delete, overwrite, or rename the chroot folder itself, or pass traversal checkpoint IDs.
    await expect(mgr.delete('')).rejects.toThrow();
    await expect(mgr.delete('/')).rejects.toThrow();
    await expect(mgr.rename('', 'x')).rejects.toThrow();
    await expect(mgr.rename('x', '')).rejects.toThrow();
    await expect(mgr.save('', { type: 'file', content: '' })).rejects.toThrow();
    await expect(mgr.restoreCheckpoint('ok.txt', '../kernels')).rejects.toThrow();
    await expect(mgr.deleteCheckpoint('ok.txt', 'a/b')).rejects.toThrow();

    // Belt-and-suspenders Layer 2: confinedFetch blocks direct escapes AND unsafe in-root suffixes.
    await expect(mgr.serverSettings.fetch('http://127.0.0.1:8888/api/kernels')).rejects.toThrow();
    await expect(mgr.serverSettings.fetch('http://127.0.0.1:8888/api/terminals')).rejects.toThrow();
    await expect(
      mgr.serverSettings.fetch('http://127.0.0.1:8888/api/host/grants/foo'),
    ).rejects.toThrow();
    await expect(
      mgr.serverSettings.fetch('http://127.0.0.1:8888/api/contents/Users/alice/trips-other/a.txt'),
    ).rejects.toThrow();
    await expect(
      mgr.serverSettings.fetch(
        'http://127.0.0.1:8888/api/contents/Users/alice/trips/../../kernels',
      ),
    ).rejects.toThrow();
    await expect(
      mgr.serverSettings.fetch(
        'http://127.0.0.1:8888/api/contents/Users/alice/trips/%2e%2e/secret',
      ),
    ).rejects.toThrow();
    await expect(
      mgr.serverSettings.fetch('http://evil.example/api/contents/Users/alice/trips/a.txt'),
    ).rejects.toThrow();
    // In-root URLs that WHATWG `new URL` leaves inside `allowedPathname` must be rejected by `unsafeSuffix`.
    for (const unsafeInRoot of [
      'http://127.0.0.1:8888/api/contents/Users/alice/trips/a//b',
      'http://127.0.0.1:8888/api/contents/Users/alice/trips/a%2fb',
      'http://127.0.0.1:8888/api/contents/Users/alice/trips/a%5cb',
      'http://127.0.0.1:8888/api/contents/Users/alice/trips/a%00b',
      'http://127.0.0.1:8888/api/contents/Users/alice/trips/a%2eb',
      'http://127.0.0.1:8888/api/contents/Users/alice/trips/a%ZZ',
    ]) {
      await expect(mgr.serverSettings.fetch(unsafeInRoot)).rejects.toThrow();
    }

    expect(fetchSpy).not.toHaveBeenCalled();

    // Positive control: a legitimate in-root URL reaches `fetchSpy`.
    await mgr.serverSettings.fetch('http://127.0.0.1:8888/api/contents/Users/alice/trips/ok.txt');
    expect(fetchSpy).toHaveBeenCalledTimes(1);
  });

  it('validates all 12 methods, save path stripping, and every checkpoint id condition directly on wrapDriveContents without confinedFetch (#292)', async () => {
    const stub = {
      get: vi.fn(async (p: string) => ({
        name: p.split('/').pop() ?? '',
        path: p,
        type: 'file',
        format: 'text',
        content: 'ok',
        created: '',
        last_modified: '',
        mimetype: null,
        writable: true,
      })),
      getDownloadUrl: vi.fn(async (p: string) => `http://127.0.0.1/files/${p}`),
      newUntitled: vi.fn(async (opts?: Contents.ICreateOptions) => ({
        name: 'Untitled',
        path: `${opts?.path ?? ''}/Untitled`,
        type: 'file',
        format: 'text',
        content: '',
        created: '',
        last_modified: '',
        mimetype: null,
        writable: true,
      })),
      delete: vi.fn(async (_p: string) => {}),
      rename: vi.fn(async (_oldPath: string, newPath: string) => ({
        name: newPath.split('/').pop() ?? '',
        path: newPath,
        type: 'file',
        format: 'text',
        content: '',
        created: '',
        last_modified: '',
        mimetype: null,
        writable: true,
      })),
      overwrite: vi.fn(async (_oldPath: string, newPath: string) => ({
        name: newPath.split('/').pop() ?? '',
        path: newPath,
        type: 'file',
        format: 'text',
        content: '',
        created: '',
        last_modified: '',
        mimetype: null,
        writable: true,
      })),
      save: vi.fn(async (p: string, _opts?: Partial<Contents.IModel>) => ({
        name: p.split('/').pop() ?? '',
        path: p,
        type: 'file',
        format: 'text',
        content: '',
        created: '',
        last_modified: '',
        mimetype: null,
        writable: true,
      })),
      copy: vi.fn(async (p: string, toDir: string) => ({
        name: p.split('/').pop() ?? '',
        path: `${toDir}/${p.split('/').pop() ?? ''}`,
        type: 'file',
        format: 'text',
        content: '',
        created: '',
        last_modified: '',
        mimetype: null,
        writable: true,
      })),
      createCheckpoint: vi.fn(async (_p: string) => ({ id: 'cp1', last_modified: '' })),
      listCheckpoints: vi.fn(async (_p: string) => [{ id: 'cp1', last_modified: '' }]),
      restoreCheckpoint: vi.fn(async (_p: string, _id: string) => {}),
      deleteCheckpoint: vi.fn(async (_p: string, _id: string) => {}),
    };

    const allSpies = Object.values(stub);
    const resetAll = () => allSpies.forEach(fn => fn.mockClear());
    const expectZeroCalls = () => allSpies.forEach(fn => expect(fn).not.toHaveBeenCalled());

    const wrapped = wrapDriveContents(stub as unknown as Contents.IManager, {
      root: 'Users/alice/trips',
    });

    // 1. Every one of the 12 methods rejects traversal/unsafe paths with ZERO underlying calls.
    for (const bad of ['../kernels', 'a/../../etc', 'drive%3afoo', 'a\\b', 'a\0b']) {
      resetAll();
      await expect(wrapped.get(bad)).rejects.toThrow();
      await expect(wrapped.getDownloadUrl(bad)).rejects.toThrow();
      await expect(wrapped.newUntitled({ path: bad, type: 'file' })).rejects.toThrow();
      await expect(wrapped.delete(bad)).rejects.toThrow();
      await expect(wrapped.rename(bad, 'ok.txt')).rejects.toThrow();
      await expect(wrapped.rename('ok.txt', bad)).rejects.toThrow();
      await expect(wrapped.overwrite!(bad, 'ok.txt')).rejects.toThrow();
      await expect(wrapped.overwrite!('ok.txt', bad)).rejects.toThrow();
      await expect(wrapped.save(bad, { type: 'file', content: 'x' })).rejects.toThrow();
      await expect(wrapped.copy(bad, '')).rejects.toThrow();
      await expect(wrapped.copy('ok.txt', bad)).rejects.toThrow();
      await expect(wrapped.createCheckpoint(bad)).rejects.toThrow();
      await expect(wrapped.listCheckpoints(bad)).rejects.toThrow();
      await expect(wrapped.restoreCheckpoint(bad, 'cp1')).rejects.toThrow();
      await expect(wrapped.deleteCheckpoint(bad, 'cp1')).rejects.toThrow();
      expectZeroCalls();
    }

    // 2. Non-root-allowed methods reject empty / root paths with ZERO underlying calls.
    resetAll();
    await expect(wrapped.getDownloadUrl('')).rejects.toThrow();
    await expect(wrapped.delete('')).rejects.toThrow();
    await expect(wrapped.rename('', 'b.txt')).rejects.toThrow();
    await expect(wrapped.rename('a.txt', '')).rejects.toThrow();
    await expect(wrapped.overwrite!('', 'b.txt')).rejects.toThrow();
    await expect(wrapped.overwrite!('a.txt', '')).rejects.toThrow();
    await expect(wrapped.save('', { type: 'file', content: '' })).rejects.toThrow();
    await expect(wrapped.copy('', 'sub')).rejects.toThrow();
    await expect(wrapped.createCheckpoint('')).rejects.toThrow();
    await expect(wrapped.listCheckpoints('')).rejects.toThrow();
    await expect(wrapped.restoreCheckpoint('', 'cp1')).rejects.toThrow();
    await expect(wrapped.deleteCheckpoint('', 'cp1')).rejects.toThrow();
    expectZeroCalls();

    // 3. Every individual `validateCheckpointId` guard is uniquely triggered (no `includes('/')` masking).
    const badCheckpointIds: unknown[] = [
      123, // non-string
      '', // empty
      'a/b', // forward slash
      'a\\b', // backslash
      '.', // dot
      '..', // dot-dot
      'a\0b', // control char (NUL)
      'a\x7fb', // control char (DEL)
      '%2e%2e', // encoded traversal
      'a%2fb', // encoded slash
    ];
    resetAll();
    for (const badId of badCheckpointIds) {
      await expect(wrapped.restoreCheckpoint('ok.txt', badId as string)).rejects.toThrow(
        /Invalid checkpoint id/,
      );
      await expect(wrapped.deleteCheckpoint('ok.txt', badId as string)).rejects.toThrow(
        /Invalid checkpoint id/,
      );
    }
    expectZeroCalls();

    // 4. Positive path prefixing, root stripping, and `save` stripping caller-supplied `path`.
    resetAll();
    expect((await wrapped.get('note.txt')).path).toBe('note.txt');
    expect(stub.get).toHaveBeenCalledWith('Users/alice/trips/note.txt', undefined);

    expect(await wrapped.getDownloadUrl('note.txt')).toBe(
      'http://127.0.0.1/files/Users/alice/trips/note.txt',
    );
    expect(stub.getDownloadUrl).toHaveBeenCalledWith('Users/alice/trips/note.txt');

    expect((await wrapped.newUntitled({ path: 'sub', type: 'file' })).path).toBe('sub/Untitled');
    expect(stub.newUntitled).toHaveBeenCalledWith({ path: 'Users/alice/trips/sub', type: 'file' });

    await wrapped.delete('note.txt');
    expect(stub.delete).toHaveBeenCalledWith('Users/alice/trips/note.txt');

    expect((await wrapped.rename('a.txt', 'b.txt')).path).toBe('b.txt');
    expect(stub.rename).toHaveBeenCalledWith('Users/alice/trips/a.txt', 'Users/alice/trips/b.txt');

    expect((await wrapped.overwrite!('a.txt', 'b.txt')).path).toBe('b.txt');
    expect(stub.overwrite).toHaveBeenCalledWith(
      'Users/alice/trips/a.txt',
      'Users/alice/trips/b.txt',
    );

    expect(
      (
        await wrapped.save('note.txt', {
          type: 'file',
          path: '../escaped.txt',
          content: 'hi',
          format: 'text',
        })
      ).path,
    ).toBe('note.txt');
    expect(stub.save).toHaveBeenCalledWith('Users/alice/trips/note.txt', {
      type: 'file',
      content: 'hi',
      format: 'text',
    });
    expect('path' in (stub.save.mock.calls[0]![1] as Record<string, unknown>)).toBe(false);

    expect((await wrapped.copy('a.txt', 'sub')).path).toBe('sub/a.txt');
    expect(stub.copy).toHaveBeenCalledWith('Users/alice/trips/a.txt', 'Users/alice/trips/sub');

    await wrapped.createCheckpoint('note.txt');
    expect(stub.createCheckpoint).toHaveBeenCalledWith('Users/alice/trips/note.txt');
    await wrapped.listCheckpoints('note.txt');
    expect(stub.listCheckpoints).toHaveBeenCalledWith('Users/alice/trips/note.txt');
    await wrapped.restoreCheckpoint('note.txt', 'cp-1');
    expect(stub.restoreCheckpoint).toHaveBeenCalledWith('Users/alice/trips/note.txt', 'cp-1');
    await wrapped.deleteCheckpoint('note.txt', 'cp-1');
    expect(stub.deleteCheckpoint).toHaveBeenCalledWith('Users/alice/trips/note.txt', 'cp-1');

    // 5. Optional `overwrite` stays undefined when the underlying manager doesn't define it,
    // and unchrooted mode (`lite.ts:114`) still blocks traversal directly.
    const { overwrite: _omit, ...withoutOverwrite } = stub;
    const unchrooted = wrapDriveContents(withoutOverwrite as unknown as Contents.IManager);
    expect(unchrooted.overwrite).toBeUndefined();
    resetAll();
    await expect(unchrooted.delete('../kernels')).rejects.toThrow();
    expect(stub.delete).not.toHaveBeenCalled();
  });
});

describe('startPyodideHostKernel', () => {
  it('emits starting while loading and answers kernel_info_request on both shell and control', async () => {
    const { createKernel, created } = makeFakeFactory();
    const events: SentEvent[] = [];

    const host = startPyodideHostKernel({
      id: 'k-py-1',
      location: 'Ganymede/trips',
      params: '{"n":2}',
      allowPackageInstalls: false,
      contents: { baseUrl: 'http://127.0.0.1:8888/', token: 'tok' },
      createKernel:
        createKernel as unknown as typeof import('./pyodide-kernel').createPyodideKernel,
      canInterruptInPlace: () => true,
    });

    expect(created).toHaveLength(1);
    expect(created[0]!.options).toMatchObject({
      id: 'k-py-1',
      name: 'python',
      location: '',
      initialDirectory: '',
      params: '{"n":2}',
      mountDrive: true,
      allowPackageInstalls: false,
    });

    host.onMessage((channel, msg) => events.push({ channel, msg: msg as KernelMessage.IMessage }));

    // Immediately emits `starting` when listener attaches before Pyodide is ready.
    expect(events).toHaveLength(1);
    expect(events[0]!.channel).toBe('iopub');
    expect(events[0]!.msg.header.msg_type).toBe('status');
    expect((events[0]!.msg.content as { execution_state: string }).execution_state).toBe(
      'starting',
    );

    // ganymede-kernel-host's nudge probes both shell and control while loading.
    const shellProbe = req('shell', 'kernel_info_request', {}, 'ki-shell');
    const controlProbe = req('control', 'kernel_info_request', {}, 'ki-control');
    host.send('shell', shellProbe);
    host.send('control', controlProbe);

    // No kernel_info_reply until ready resolves.
    await Promise.resolve();
    expect(events.filter(e => e.msg.header.msg_type === 'kernel_info_reply')).toHaveLength(0);

    created[0]!.resolveReady();
    await vi.waitFor(() =>
      expect(events.filter(e => e.msg.header.msg_type === 'kernel_info_reply')).toHaveLength(2),
    );

    const replies = events.filter(e => e.msg.header.msg_type === 'kernel_info_reply');
    expect(replies[0]!.channel).toBe('shell');
    expect((replies[0]!.msg.parent_header as { msg_id?: string }).msg_id).toBe('ki-shell');
    expect(replies[1]!.channel).toBe('control');
    expect((replies[1]!.msg.parent_header as { msg_id?: string }).msg_id).toBe('ki-control');

    host.stop();
  });

  it('disables mountDrive when not cross-origin isolated (kernel.html has no service worker)', () => {
    const { createKernel, created } = makeFakeFactory();
    const host = startPyodideHostKernel({
      id: 'k-py-noiso',
      contents: { baseUrl: 'http://127.0.0.1:8888/', token: 'tok' },
      createKernel:
        createKernel as unknown as typeof import('./pyodide-kernel').createPyodideKernel,
      canInterruptInPlace: () => false,
    });
    expect(created[0]!.options.mountDrive).toBe(false);
    host.stop();
  });

  it('answers comm_info_request on shell and relays input_reply without blocking behind execute', async () => {
    const { createKernel, created } = makeFakeFactory();
    const events: SentEvent[] = [];
    let releaseExecute!: () => void;

    const host = startPyodideHostKernel({
      id: 'k-py-io',
      createKernel:
        createKernel as unknown as typeof import('./pyodide-kernel').createPyodideKernel,
      canInterruptInPlace: () => true,
    });
    host.onMessage((channel, msg) => events.push({ channel, msg: msg as KernelMessage.IMessage }));
    created[0]!.resolveReady();

    created[0]!.commInfoRequest.mockResolvedValueOnce({
      status: 'ok',
      comms: { 'comm-1': { target_name: 'jupyter.widget' } },
    });
    host.send(
      'shell',
      req('shell', 'comm_info_request', { target_name: 'jupyter.widget' }, 'ci-1'),
    );
    await vi.waitFor(() =>
      expect(events.some(e => e.msg.header.msg_type === 'comm_info_reply')).toBe(true),
    );
    const commReply = events.find(e => e.msg.header.msg_type === 'comm_info_reply')!;
    expect(commReply.channel).toBe('shell');
    expect(commReply.msg.content).toEqual({
      status: 'ok',
      comms: { 'comm-1': { target_name: 'jupyter.widget' } },
    });

    // Block an execute_request in flight and verify input_reply bypasses the serial queue.
    created[0]!.handleMessage.mockImplementationOnce(
      () => new Promise<void>(resolve => (releaseExecute = resolve)),
    );
    host.send('shell', req('shell', 'execute_request', { code: 'input("Name: ")' }, 'exec-1'));
    await vi.waitFor(() => expect(releaseExecute).toBeDefined());

    host.send('stdin', req('stdin', 'input_reply', { status: 'ok', value: 'Ganymede' }, 'in-1'));
    expect(created[0]!.inputReply).toHaveBeenCalledWith({ status: 'ok', value: 'Ganymede' });
    releaseExecute();
    host.stop();
  });

  it('handles interrupt_request in place when isolated and restarts in place when non-isolated', async () => {
    // 1. Cross-origin isolated: in-place interrupt, same kernel survives.
    const iso = makeFakeFactory({ canInterrupt: true });
    const isoEvents: SentEvent[] = [];
    const isoHost = startPyodideHostKernel({
      id: 'k-iso',
      createKernel:
        iso.createKernel as unknown as typeof import('./pyodide-kernel').createPyodideKernel,
      canInterruptInPlace: () => true,
    });
    isoHost.onMessage((c, m) => isoEvents.push({ channel: c, msg: m as KernelMessage.IMessage }));
    iso.created[0]!.resolveReady();

    isoHost.send('control', req('control', 'interrupt_request', {}, 'int-iso'));
    expect(iso.created[0]!.interrupt).toHaveBeenCalledOnce();
    expect(iso.created).toHaveLength(1);
    expect(
      isoEvents.some(
        e =>
          e.channel === 'control' &&
          e.msg.header.msg_type === 'interrupt_reply' &&
          (e.msg.content as { status?: string }).status === 'ok',
      ),
    ).toBe(true);
    isoHost.stop();

    // 2. Non-isolated fallback: aborts in-flight execute, emits restarting + reason, spawns replacement.
    const nonIso = makeFakeFactory({ canInterrupt: false });
    const nonIsoEvents: SentEvent[] = [];
    const nonIsoHost = startPyodideHostKernel({
      id: 'k-noniso',
      createKernel:
        nonIso.createKernel as unknown as typeof import('./pyodide-kernel').createPyodideKernel,
      canInterruptInPlace: () => false,
    });
    nonIsoHost.onMessage((c, m) =>
      nonIsoEvents.push({ channel: c, msg: m as KernelMessage.IMessage }),
    );
    nonIso.created[0]!.resolveReady();
    nonIso.created[0]!.handleMessage.mockImplementationOnce(() => new Promise<void>(() => {}));

    nonIsoHost.send(
      'shell',
      req('shell', 'execute_request', { code: 'while True: pass' }, 'loop-1'),
    );
    await vi.waitFor(() => expect(nonIso.created[0]!.handleMessage).toHaveBeenCalledOnce());

    nonIsoHost.send('control', req('control', 'interrupt_request', {}, 'int-noniso'));
    expect(nonIso.created[0]!.terminateWorker).toHaveBeenCalledOnce();
    expect(nonIso.created[0]!.dispose).toHaveBeenCalledOnce();
    expect(nonIso.created).toHaveLength(2);

    // Aborted the active execute_request and broadcast restarting with UNISOLATED_INTERRUPT_REASON.
    expect(
      nonIsoEvents.some(
        e =>
          e.channel === 'shell' &&
          e.msg.header.msg_type === 'execute_reply' &&
          (e.msg.parent_header as { msg_id?: string }).msg_id === 'loop-1' &&
          (e.msg.content as { status?: string }).status === 'abort',
      ),
    ).toBe(true);
    expect(
      nonIsoEvents.some(
        e =>
          e.channel === 'iopub' &&
          e.msg.header.msg_type === 'status' &&
          (e.msg.content as { execution_state?: string; reason?: string }).execution_state ===
            'restarting' &&
          (e.msg.content as { execution_state?: string; reason?: string }).reason ===
            UNISOLATED_INTERRUPT_REASON,
      ),
    ).toBe(true);
    expect(
      nonIsoEvents.some(
        e => e.channel === 'control' && e.msg.header.msg_type === 'interrupt_reply',
      ),
    ).toBe(true);

    // Replacement kernel becomes ready and emits idle.
    nonIso.created[1]!.resolveReady();
    await vi.waitFor(() =>
      expect(
        nonIsoEvents.some(
          e =>
            e.channel === 'iopub' &&
            e.msg.header.msg_type === 'status' &&
            Object.keys(e.msg.parent_header).length === 0 &&
            (e.msg.content as { execution_state?: string }).execution_state === 'idle',
        ),
      ).toBe(true),
    );
    nonIsoHost.stop();
  });

  it('answers shutdown_request, disposes the kernel, and resolves closed; reports unexpected boot failure', async () => {
    const ok = makeFakeFactory();
    const okEvents: SentEvent[] = [];
    const okHost = startPyodideHostKernel({
      id: 'k-shut',
      createKernel:
        ok.createKernel as unknown as typeof import('./pyodide-kernel').createPyodideKernel,
      canInterruptInPlace: () => true,
    });
    okHost.onMessage((c, m) => okEvents.push({ channel: c, msg: m as KernelMessage.IMessage }));
    okHost.send('control', req('control', 'shutdown_request', { restart: true }, 'sd-1'));
    await okHost.closed;
    expect(ok.created[0]!.terminateWorker).toHaveBeenCalledOnce();
    expect(ok.created[0]!.dispose).toHaveBeenCalledOnce();
    expect(
      okEvents.some(
        e =>
          e.channel === 'control' &&
          e.msg.header.msg_type === 'shutdown_reply' &&
          (e.msg.content as { restart?: boolean }).restart === true,
      ),
    ).toBe(true);

    // Unexpected startup failure resolves `closed` so the host reports the kernel dead.
    const fail = makeFakeFactory();
    const failHost = startPyodideHostKernel({
      id: 'k-fail',
      createKernel:
        fail.createKernel as unknown as typeof import('./pyodide-kernel').createPyodideKernel,
      canInterruptInPlace: () => true,
    });
    fail.created[0]!.rejectReady(new Error('wasm failed'));
    await failHost.closed;
    expect(fail.created[0]!.dispose).toHaveBeenCalledOnce();
  });

  it('refuses to mount DriveFS or attach token when location is empty or unsafe (never exposes /)', () => {
    for (const badLocation of [undefined, '', '/', '../etc']) {
      const { createKernel, created } = makeFakeFactory();
      const host = startPyodideHostKernel({
        id: `k-unconfined-${String(badLocation)}`,
        location: badLocation,
        contents: { baseUrl: 'http://127.0.0.1:8888/', token: 'secret-tok' },
        createKernel:
          createKernel as unknown as typeof import('./pyodide-kernel').createPyodideKernel,
        canInterruptInPlace: () => true,
      });
      expect(created[0]!.options.mountDrive).toBe(false);
      const cm = created[0]!.options.contentsManager as Contents.IManager;
      expect(cm.serverSettings.token).toBe('');
      host.stop();
    }
  });

  it('aborts in-flight AND queued executes on non-isolated interrupt (mid-execute and mid-boot) without stranding or mis-routing', async () => {
    // Case A: Mid-execute with #1 unsettled (terminated comlink worker) and #2 queued behind it.
    const midExec = makeFakeFactory({ canInterrupt: false });
    const midExecEvents: SentEvent[] = [];
    const midExecHost = startPyodideHostKernel({
      id: 'k-q-exec',
      createKernel:
        midExec.createKernel as unknown as typeof import('./pyodide-kernel').createPyodideKernel,
      canInterruptInPlace: () => false,
    });
    midExecHost.onMessage((c, m) =>
      midExecEvents.push({ channel: c, msg: m as KernelMessage.IMessage }),
    );
    midExec.created[0]!.resolveReady();
    // Simulate terminated comlink worker whose execute promise never settles.
    midExec.created[0]!.handleMessage.mockImplementationOnce(() => new Promise<void>(() => {}));

    midExecHost.send('shell', req('shell', 'execute_request', { code: 'while True: pass' }, 'e1'));
    midExecHost.send('shell', req('shell', 'execute_request', { code: 'x = 2' }, 'e2'));
    await vi.waitFor(() => expect(midExec.created[0]!.handleMessage).toHaveBeenCalledOnce());

    midExecHost.send('control', req('control', 'interrupt_request', {}, 'int-a'));
    const abortedA = midExecEvents.filter(
      e =>
        e.channel === 'shell' &&
        e.msg.header.msg_type === 'execute_reply' &&
        (e.msg.content as { status?: string }).status === 'abort',
    );
    expect(abortedA.map(e => (e.msg.parent_header as { msg_id?: string }).msg_id)).toEqual([
      'e1',
      'e2',
    ]);

    // Replacement kernel becomes ready; neither e1 nor e2 runs on replacement, and e3 runs cleanly.
    midExec.created[1]!.resolveReady();
    midExecHost.send('shell', req('shell', 'execute_request', { code: '1 + 1' }, 'e3'));
    await vi.waitFor(() => expect(midExec.created[1]!.handleMessage).toHaveBeenCalledOnce());
    expect(
      (midExec.created[1]!.handleMessage.mock.calls[0]![0] as KernelMessage.IMessage).header.msg_id,
    ).toBe('e3');
    midExecHost.stop();

    // Case B: Mid-boot (!isReady) with #1 awaiting ready and #2 queued behind it.
    const midBoot = makeFakeFactory({ canInterrupt: false });
    const midBootEvents: SentEvent[] = [];
    const midBootHost = startPyodideHostKernel({
      id: 'k-q-boot',
      createKernel:
        midBoot.createKernel as unknown as typeof import('./pyodide-kernel').createPyodideKernel,
      canInterruptInPlace: () => false,
    });
    midBootHost.onMessage((c, m) =>
      midBootEvents.push({ channel: c, msg: m as KernelMessage.IMessage }),
    );

    midBootHost.send('shell', req('shell', 'execute_request', { code: 'a = 1' }, 'b1'));
    midBootHost.send('shell', req('shell', 'execute_request', { code: 'b = 2' }, 'b2'));
    await Promise.resolve();

    midBootHost.send('control', req('control', 'interrupt_request', {}, 'int-b'));
    // Simulate old kernel.ready rejecting after dispose (must not re-run b2 on replacement!).
    midBoot.created[0]!.rejectReady(new Error('disposed'));

    const abortedB = midBootEvents.filter(
      e =>
        e.channel === 'shell' &&
        e.msg.header.msg_type === 'execute_reply' &&
        (e.msg.content as { status?: string }).status === 'abort',
    );
    expect(abortedB.map(e => (e.msg.parent_header as { msg_id?: string }).msg_id)).toEqual([
      'b1',
      'b2',
    ]);

    midBoot.created[1]!.resolveReady();
    await Promise.resolve();
    await Promise.resolve();
    expect(midBoot.created[1]!.handleMessage).not.toHaveBeenCalled();

    midBootHost.send('shell', req('shell', 'execute_request', { code: 'c = 3' }, 'b3'));
    await vi.waitFor(() => expect(midBoot.created[1]!.handleMessage).toHaveBeenCalledOnce());
    expect(
      (midBoot.created[1]!.handleMessage.mock.calls[0]![0] as KernelMessage.IMessage).header.msg_id,
    ).toBe('b3');
    midBootHost.stop();

    // Case C: Tail kernel_info_request and comm_info_request rejections are swallowed safely and still return to idle.
    const errFactory = makeFakeFactory();
    const errEvents: SentEvent[] = [];
    const errHost = startPyodideHostKernel({
      id: 'k-tail-err',
      createKernel:
        errFactory.createKernel as unknown as typeof import('./pyodide-kernel').createPyodideKernel,
      canInterruptInPlace: () => true,
    });
    errHost.onMessage((c, m) => errEvents.push({ channel: c, msg: m as KernelMessage.IMessage }));
    errFactory.created[0]!.kernelInfoRequest.mockRejectedValueOnce(new Error('boom'));
    errFactory.created[0]!.commInfoRequest.mockRejectedValueOnce(new Error('comm-boom'));
    errFactory.created[0]!.resolveReady();
    errHost.send('shell', req('shell', 'kernel_info_request', {}, 'ki-boom'));
    errHost.send('shell', req('shell', 'comm_info_request', {}, 'ci-boom'));
    await vi.waitFor(() => {
      for (const id of ['ki-boom', 'ci-boom']) {
        expect(
          errEvents.some(
            e =>
              e.channel === 'iopub' &&
              e.msg.header.msg_type === 'status' &&
              (e.msg.parent_header as { msg_id?: string }).msg_id === id &&
              (e.msg.content as { execution_state?: string }).execution_state === 'idle',
          ),
        ).toBe(true);
      }
    });
    errHost.stop();
  });

  it('relays debug_request busy/reply/idle on control+iopub and never blocks interrupt_request (#1119)', async () => {
    const { createKernel, created } = makeFakeFactory({ canInterrupt: true });
    const events: SentEvent[] = [];

    const host = startPyodideHostKernel({
      id: 'k-py-dbg-host',
      createKernel:
        createKernel as unknown as typeof import('./pyodide-kernel').createPyodideKernel,
      canInterruptInPlace: () => true,
    });
    host.onMessage((c, m) => events.push({ channel: c, msg: m as KernelMessage.IMessage }));
    created[0]!.resolveReady();

    // Simulate GanymedePyodideKernel emitting busy -> control debug_reply -> idle.
    created[0]!.handleMessage.mockImplementationOnce(async (msg: KernelMessage.IMessage) => {
      created[0]!.sendMessage(
        KernelMessage.createMessage({
          channel: 'iopub',
          msgType: 'status',
          session: msg.header.session,
          parentHeader: msg.header,
          content: { execution_state: 'busy' },
        }),
      );
      created[0]!.sendMessage(
        KernelMessage.createMessage({
          channel: 'control',
          msgType: 'debug_reply',
          session: msg.header.session,
          parentHeader: msg.header,
          content: {
            type: 'response',
            request_seq: 1,
            seq: 1,
            command: 'inspectVariables',
            success: true,
            body: { variables: [{ name: 'a', value: '1', type: 'int', variablesReference: 0 }] },
          } as never,
        }),
      );
      created[0]!.sendMessage(
        KernelMessage.createMessage({
          channel: 'iopub',
          msgType: 'status',
          session: msg.header.session,
          parentHeader: msg.header,
          content: { execution_state: 'idle' },
        }),
      );
    });

    events.length = 0;
    host.send(
      'control',
      req(
        'control',
        'debug_request',
        { type: 'request', seq: 1, command: 'inspectVariables' },
        'dbg-1',
      ),
    );
    await vi.waitFor(() =>
      expect(
        events.some(
          e =>
            e.channel === 'iopub' &&
            e.msg.header.msg_type === 'status' &&
            (e.msg.content as { execution_state?: string }).execution_state === 'idle',
        ),
      ).toBe(true),
    );
    expect(
      events.map(e =>
        e.msg.header.msg_type === 'status'
          ? `${e.channel}:${(e.msg.content as { execution_state: string }).execution_state}`
          : `${e.channel}:${e.msg.header.msg_type}`,
      ),
    ).toEqual(['iopub:busy', 'control:debug_reply', 'iopub:idle']);
    expect(events.find(e => e.msg.header.msg_type === 'debug_reply')).toMatchObject({
      channel: 'control',
      msg: {
        parent_header: { msg_id: 'dbg-1' },
        content: {
          command: 'inspectVariables',
          success: true,
          body: { variables: [{ name: 'a', value: '1', type: 'int', variablesReference: 0 }] },
        },
      },
    });

    // A queued debug_request behind a running execute_request never blocks interrupt_request.
    let releaseExec!: () => void;
    created[0]!.handleMessage.mockImplementationOnce(
      () => new Promise<void>(resolve => (releaseExec = resolve)),
    );
    created[0]!.handleMessage.mockImplementationOnce(async () => {});
    host.send('shell', req('shell', 'execute_request', { code: 'while True: pass' }, 'exec-loop'));
    await vi.waitFor(() => expect(releaseExec).toBeDefined());
    host.send(
      'control',
      req(
        'control',
        'debug_request',
        { type: 'request', seq: 2, command: 'inspectVariables' },
        'dbg-2',
      ),
    );
    host.send('control', req('control', 'interrupt_request', {}, 'int-1'));
    expect(created[0]!.interrupt).toHaveBeenCalledOnce();
    expect(
      events.some(
        e =>
          e.channel === 'control' &&
          e.msg.header.msg_type === 'interrupt_reply' &&
          (e.msg.parent_header as { msg_id?: string }).msg_id === 'int-1',
      ),
    ).toBe(true);
    releaseExec();
    host.stop();
  });
});

describe('startPyodideHostKernel subshells (#1277)', () => {
  it('sends subshell control and comm messages past a running cell, and queues the rest', async () => {
    const { createKernel, created } = makeFakeFactory();
    const host = startPyodideHostKernel({
      id: 'k-sub',
      createKernel:
        createKernel as unknown as typeof import('./pyodide-kernel').createPyodideKernel,
    });
    const fake = created[0]!;
    fake.resolveReady();
    const handled: string[] = [];
    fake.handleMessage.mockImplementation((msg: KernelMessage.IMessage) => {
      handled.push(msg.header.msg_id);
      // The first cell never finishes: it is awaiting a reply.
      return msg.header.msg_id === 'cell' ? new Promise(() => {}) : Promise.resolve();
    });
    const sub = (type: string, id: string) => {
      const msg = req('shell', type, {}, id);
      (msg.header as { subshell_id?: string }).subshell_id = 's1';
      return msg;
    };

    host.send('shell', req('shell', 'execute_request', {}, 'cell'));
    await vi.waitFor(() => expect(handled).toEqual(['cell']));
    host.send('control', req('control', 'create_subshell_request', {}, 'create'));
    host.send('control', req('control', 'list_subshell_request', {}, 'list'));
    host.send('control', req('control', 'delete_subshell_request', {}, 'delete'));
    host.send('shell', sub('execute_request', 'second-cell'));
    host.send('shell', req('shell', 'comm_msg', {}, 'main-comm'));
    host.send('shell', sub('comm_open', 'open'));
    host.send('shell', sub('comm_msg', 'reply'));
    host.send('shell', sub('comm_close', 'close'));
    host.send('shell', sub('comm_info_request', 'info'));
    host.send('shell', sub('kernel_info_request', 'kernel-info'));
    await new Promise(r => setTimeout(r, 0));

    expect(handled).toEqual([
      'cell',
      'create',
      'list',
      'delete',
      'open',
      'reply',
      'close',
      'info',
      'kernel-info',
    ]);
    host.stop();
  });
});
