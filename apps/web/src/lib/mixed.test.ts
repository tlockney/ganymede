import type { Kernel, KernelSpec, ServerConnection, Session } from '@jupyterlab/services';
import { describe, expect, it, vi } from 'vitest';
import { isPageSpec } from './kernel-device';
import {
  MixedKernelClient,
  MixedKernelSpecClient,
  MixedSessionClient,
  Owners,
  inApp,
  dispatchingSocket,
  kernelIdFrom,
} from './mixed';

const settings = {} as ServerConnection.ISettings;

function spec(name: string, display_name: string): KernelSpec.ISpecModel {
  return { name, display_name, language: 'typescript', argv: [], resources: {} };
}

function specClient(specs: KernelSpec.ISpecModels): KernelSpec.IKernelSpecAPIClient {
  return { serverSettings: settings, get: async () => specs };
}

/** Owners whose page kernels are `pageKernels`, with the page's specs merged in. */
async function setup(pageKernels: Set<string> = new Set()) {
  const owners = new Owners({ hasKernel: id => pageKernels.has(id) });
  const specs = new MixedKernelSpecClient(
    settings,
    specClient({
      default: 'cdp-node',
      kernelspecs: {
        'cdp-node': spec('cdp-node', 'TypeScript (Node)'),
        javascript: spec('javascript', 'JavaScript (Node)'),
      },
    }),
    specClient({
      default: 'cdp-browser',
      kernelspecs: {
        'cdp-browser': spec('cdp-browser', 'TypeScript (cdp-kernel)'),
        python: {
          name: 'python',
          display_name: 'Python (Pyodide)',
          language: 'python',
          argv: [],
          resources: {},
        },
        javascript: spec('javascript', 'JavaScript (Web Worker)'),
      },
    }),
    owners,
  );
  return { owners, merged: await specs.get() };
}

describe('MixedKernelSpecClient', () => {
  it("adds the page's cdp-kernel and Pyodide specs, marked as in the app, and no other", async () => {
    const { owners, merged } = await setup();
    expect(merged.default).toBe('cdp-node');
    expect(Object.keys(merged.kernelspecs).sort()).toEqual([
      'cdp-browser',
      'cdp-node',
      'javascript',
      'python',
    ]);
    expect(merged.kernelspecs['cdp-browser']!.display_name).toBe('TypeScript (cdp-kernel, in app)');
    expect(merged.kernelspecs.python!.display_name).toBe('Python (Pyodide, in app)');
    // The page's Web Worker kernel stays out; the server's keeps its name.
    expect(merged.kernelspecs.javascript!.display_name).toBe('JavaScript (Node)');
    expect([...owners.pageSpecs].sort()).toEqual(['cdp-browser', 'python']);
    // Marked, so the header can say it runs here (#801); the server's aren't.
    expect(isPageSpec(merged.kernelspecs['cdp-browser'])).toBe(true);
    expect(isPageSpec(merged.kernelspecs.python)).toBe(true);
    expect(isPageSpec(merged.kernelspecs['cdp-node'])).toBe(false);
  });

  it("keeps a server's python3 as default and skips page python if the server already has python", async () => {
    const owners = new Owners({ hasKernel: () => false });
    const specs = new MixedKernelSpecClient(
      settings,
      specClient({
        default: 'python3',
        kernelspecs: {
          python3: { ...spec('python3', 'Python 3 (ipykernel)'), language: 'python' },
          python: { ...spec('python', 'Python (server)'), language: 'python' },
        },
      }),
      specClient({
        default: 'cdp-browser',
        kernelspecs: {
          'cdp-browser': spec('cdp-browser', 'TypeScript (cdp-kernel)'),
          python: { ...spec('python', 'Python (Pyodide)'), language: 'python' },
        },
      }),
      owners,
    );
    const merged = await specs.get();
    expect(merged.default).toBe('python3');
    expect(merged.kernelspecs.python!.display_name).toBe('Python (server)');
    expect(isPageSpec(merged.kernelspecs.python)).toBe(false);
    expect([...owners.pageSpecs]).toEqual(['cdp-browser']);
  });
});

describe('inApp', () => {
  it('marks a display name', () => {
    expect(inApp('TypeScript (cdp-kernel)')).toBe('TypeScript (cdp-kernel, in app)');
    expect(inApp('Python (Pyodide)')).toBe('Python (Pyodide, in app)');
    expect(inApp('Deno')).toBe('Deno (in app)');
  });
});

function kernelClient(prefix: string): Kernel.IKernelAPIClient & { calls: string[] } {
  const calls: string[] = [];
  return {
    calls,
    serverSettings: settings,
    listRunning: async () => [{ id: `${prefix}-k`, name: prefix }],
    getModel: async id => (calls.push(`getModel ${id}`), { id, name: prefix }),
    startNew: async options => (
      calls.push(`startNew ${options?.name}`),
      { id: `${prefix}-new`, name: options!.name! }
    ),
    restart: async id => void calls.push(`restart ${id}`),
    interrupt: async id => void calls.push(`interrupt ${id}`),
    shutdown: async id => void calls.push(`shutdown ${id}`),
  };
}

describe('MixedKernelClient', () => {
  it('starts by spec name and routes later calls by kernel id', async () => {
    const { owners } = await setup(new Set(['page-k']));
    const server = kernelClient('server');
    const page = kernelClient('page');
    const client = new MixedKernelClient(settings, server, page, owners);

    expect((await client.startNew({ name: 'cdp-browser' })).id).toBe('page-new');
    expect((await client.startNew({ name: 'cdp-node' })).id).toBe('server-new');
    await client.interrupt('page-k');
    await client.restart('server-k');
    await client.shutdown('page-k');
    expect(page.calls).toEqual(['startNew cdp-browser', 'interrupt page-k', 'shutdown page-k']);
    expect(server.calls).toEqual(['startNew cdp-node', 'restart server-k']);
    expect((await client.listRunning()).map(k => k.id)).toEqual(['server-k', 'page-k']);
  });

  it('keeps routing a page kernel to the page after it ends', async () => {
    const { owners } = await setup();
    const client = new MixedKernelClient(
      settings,
      kernelClient('server'),
      kernelClient('page'),
      owners,
    );
    const { id } = await client.startNew({ name: 'cdp-browser' });
    // hasKernel no longer knows it (setup's set is empty), as during a restart.
    expect(owners.ofKernel(id)).toBe('page');
  });
});

function sessionClient(prefix: string) {
  let n = 0;
  const running = new Map<string, Session.IModel>();
  const client: Session.ISessionAPIClient = {
    serverSettings: settings,
    listRunning: async () => [...running.values()],
    getModel: async id => running.get(id)!,
    startNew: async options => {
      const kernel = options.kernel as { name?: string };
      const model: Session.IModel = {
        id: `${prefix}-s${++n}`,
        path: options.path,
        name: options.name,
        type: options.type,
        kernel: { id: `${prefix}-k${n}`, name: kernel?.name ?? '' },
      };
      running.set(model.id, model);
      return model;
    },
    shutdown: async id => void running.delete(id),
    update: vi.fn(async model => {
      const current = running.get(model.id)!;
      const next = { ...current, ...(model as Partial<Session.IModel>), kernel: current.kernel };
      running.set(model.id, next);
      return next;
    }),
  };
  return { client, running };
}

describe('MixedSessionClient', () => {
  const options = (kernel: string): Session.ISessionOptions => ({
    path: 'moons.ipynb',
    name: 'moons.ipynb',
    type: 'notebook',
    kernel: { name: kernel },
  });

  it('starts each session on the side of its kernel and lists both', async () => {
    const { owners } = await setup();
    const server = sessionClient('server');
    const page = sessionClient('page');
    const client = new MixedSessionClient(settings, server.client, page.client, owners);

    expect((await client.startNew(options('cdp-browser'))).id).toBe('page-s1');
    expect((await client.startNew(options('cdp-node'))).id).toBe('server-s1');
    expect(page.running.size).toBe(1);
    expect((await client.listRunning()).map(s => s.id).sort()).toEqual(['page-s1', 'server-s1']);
  });

  it("moves a session to the other side when its kernel changes, keeping the UI's id", async () => {
    const { owners } = await setup();
    const server = sessionClient('server');
    const page = sessionClient('page');
    const client = new MixedSessionClient(settings, server.client, page.client, owners);

    const started = await client.startNew(options('cdp-node'));
    const moved = await client.update({ id: started.id, kernel: { name: 'cdp-browser' } });
    expect(moved.id).toBe(started.id);
    expect(moved.path).toBe('moons.ipynb');
    expect(moved.kernel?.name).toBe('cdp-browser');
    expect(server.running.size).toBe(0);
    expect(page.running.size).toBe(1);

    // Later calls reach the page's session under the same id.
    expect((await client.getModel(started.id)).kernel?.name).toBe('cdp-browser');
    expect((await client.listRunning()).map(s => s.id)).toEqual([started.id]);
    await client.shutdown(started.id);
    expect(page.running.size).toBe(0);
  });

  it('lists the session once, under its id, while it moves', async () => {
    const { owners } = await setup();
    const server = sessionClient('server');
    const page = sessionClient('page');
    const client = new MixedSessionClient(settings, server.client, page.client, owners);
    const started = await client.startNew(options('cdp-node'));

    // Hold the page's start until a listing has begun.
    let release!: () => void;
    const held = new Promise<void>(r => (release = r));
    const start = page.client.startNew.bind(page.client);
    page.client.startNew = async o => (await held, start(o));

    const moving = client.update({ id: started.id, kernel: { name: 'cdp-browser' } });
    const listing = client.listRunning();
    await Promise.resolve();
    release();
    const [moved, listed] = await Promise.all([moving, listing]);
    expect(moved.id).toBe(started.id);
    expect(listed.map(s => [s.id, s.kernel?.name])).toEqual([[started.id, 'cdp-browser']]);
    expect(server.running.size).toBe(0);
  });

  it('leaves the session where it was when the move fails', async () => {
    const { owners } = await setup();
    const server = sessionClient('server');
    const page = sessionClient('page');
    const client = new MixedSessionClient(settings, server.client, page.client, owners);
    const started = await client.startNew(options('cdp-node'));
    page.client.startNew = async () => {
      throw new Error('no kernel');
    };

    await expect(
      client.update({ id: started.id, kernel: { name: 'cdp-browser' } }),
    ).rejects.toThrow('no kernel');
    expect(server.running.size).toBe(1);
    expect((await client.getModel(started.id)).kernel?.name).toBe('cdp-node');
    expect((await client.listRunning()).map(s => s.id)).toEqual([started.id]);
  });

  it('forgets sessions that ended elsewhere', async () => {
    const { owners } = await setup();
    const server = sessionClient('server');
    const page = sessionClient('page');
    const client = new MixedSessionClient(settings, server.client, page.client, owners);
    const started = await client.startNew(options('cdp-node'));
    await client.update({ id: started.id, kernel: { name: 'cdp-browser' } });
    page.running.clear();
    expect(await client.listRunning()).toEqual([]);
    expect(owners.sessionCount).toBe(0);
  });

  it('keeps a session started while a listing runs', async () => {
    const { owners } = await setup();
    const server = sessionClient('server');
    const page = sessionClient('page');
    const client = new MixedSessionClient(settings, server.client, page.client, owners);

    let release!: () => void;
    const held = new Promise<void>(r => (release = r));
    const list = server.client.listRunning.bind(server.client);
    server.client.listRunning = async () => (await held, list());

    const listing = client.listRunning();
    await Promise.resolve();
    const started = await client.startNew(options('cdp-browser'));
    release();
    await listing;
    expect(owners.ofSession(started.id).side).toBe('page');
  });

  it('keeps a move when ending the old session fails', async () => {
    const { owners } = await setup();
    const server = sessionClient('server');
    const page = sessionClient('page');
    const client = new MixedSessionClient(settings, server.client, page.client, owners);
    const started = await client.startNew(options('cdp-node'));
    server.client.shutdown = async () => {
      throw new Error('busy');
    };
    vi.spyOn(console, 'warn').mockImplementation(() => {});

    await client.update({ id: started.id, kernel: { name: 'cdp-browser' } });
    expect(server.running.size).toBe(1);
    const listed = await client.listRunning();
    expect(listed.map(s => [s.id, s.kernel?.name])).toEqual([[started.id, 'cdp-browser']]);
    expect(owners.ofSession(started.id).side).toBe('page');

    // Once ending it works, the next listing ends it.
    server.client.shutdown = async id => void server.running.delete(id);
    await client.listRunning();
    await Promise.resolve();
    expect(server.running.size).toBe(0);
  });

  it('updates in place when the kernel stays on the same side', async () => {
    const { owners } = await setup();
    const server = sessionClient('server');
    const page = sessionClient('page');
    const client = new MixedSessionClient(settings, server.client, page.client, owners);

    const started = await client.startNew(options('cdp-node'));
    await client.update({ id: started.id, path: 'renamed.ipynb' });
    expect(server.client.update).toHaveBeenCalledOnce();
    expect((await client.getModel(started.id)).path).toBe('renamed.ipynb');
  });
});

describe('kernelIdFrom', () => {
  it("reads the id from a kernel's channels URL", () => {
    expect(
      kernelIdFrom('ws://127.0.0.1:8888/api/kernels/a%2Fb/channels?session_id=x&token=t'),
    ).toBe('a/b');
    expect(kernelIdFrom('ws://127.0.0.1:8888/api/events/subscribe')).toBeUndefined();
  });
});

describe('dispatchingSocket', () => {
  it('opens a server socket through the given WebSocket, not the global one', () => {
    const urls: string[] = [];
    class Given {
      constructor(readonly url: string) {
        urls.push(url);
      }
    }
    const Socket = dispatchingSocket(
      url => url.includes('/api/kernels/page-1/'),
      Given as unknown as typeof WebSocket,
    );
    const ws = new Socket('ws://h/api/kernels/server-1/channels');
    expect(ws).toBeInstanceOf(Given);
    expect(urls).toEqual(['ws://h/api/kernels/server-1/channels']);
    // An error from the given class (a confined one throws) reaches the caller.
    const Refusing = dispatchingSocket(
      () => false,
      class {
        constructor() {
          throw new Error('refused');
        }
      } as unknown as typeof WebSocket,
    );
    expect(() => new Refusing('ws://h/x')).toThrow('refused');
  });
});
