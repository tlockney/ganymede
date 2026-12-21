// @vitest-environment node
import { YNotebook } from '@jupyter/ydoc';
import {
  ServerConnection,
  type Contents,
  type Kernel,
  type KernelMessage,
} from '@jupyterlab/services';
import { createModels } from '@earendil-works/pi-ai/models';
import {
  fauxAssistantMessage,
  fauxProvider,
  fauxText,
  fauxToolCall,
} from '@earendil-works/pi-ai/providers/faux';
import { MemoryStorage, ToolResultEntry } from '@earendil-works/pi-durable';
import { describe, expect, it, vi } from 'vitest';
import {
  ApprovalPolicy,
  createNotebookExtension,
  openAgent,
  probeTerminalsAvailable,
  resolveWorkspacePath,
  runShellCommand,
  stripAnsi,
  type Approve,
  type ApproveResult,
  type NotebookTarget,
  type ProposedEditRequest,
} from './index';
import { KERNEL_INFO_WAIT_MS, runningKernelLanguage } from './tools';
import { AGENT_CELL_METADATA_KEY } from './settings';
import type { EditDecision } from './types';

function call(name: string, args: Parameters<typeof fauxToolCall>[1]) {
  return fauxAssistantMessage(fauxToolCall(name, args), { stopReason: 'toolUse' });
}

function fakeKernel() {
  const ran: string[] = [];
  const kernel = {
    requestExecute(content: { code: string }) {
      ran.push(content.code);
      const future: {
        onIOPub?: (msg: KernelMessage.IIOPubMessage) => void;
        done: Promise<unknown>;
      } = {
        done: Promise.resolve().then(() => {
          future.onIOPub?.({
            header: { msg_type: 'stream' },
            content: { name: 'stdout', text: `out:${content.code}\n` },
          } as unknown as KernelMessage.IIOPubMessage);
          return { content: { status: 'ok' } };
        }),
      };
      return future;
    },
    interrupt: vi.fn(async () => {}),
  };
  return { kernel: kernel as unknown as Kernel.IKernelConnection, ran };
}

function fakeContents(extraEntries?: [string, Partial<Contents.IModel>][]) {
  const files = new Map<string, Partial<Contents.IModel>>([
    [
      '',
      {
        name: '',
        path: '',
        type: 'directory',
        format: 'json',
        content: [
          { name: 'notes.txt', path: 'notes.txt', type: 'file', size: 120 },
          { name: 'data', path: 'data', type: 'directory' },
          { name: 'demo.ipynb', path: 'demo.ipynb', type: 'notebook', size: 2048 },
        ],
      },
    ],
    [
      'notes.txt',
      {
        name: 'notes.txt',
        path: 'notes.txt',
        type: 'file',
        format: 'text',
        content: 'hello world',
      },
    ],
    [
      'data/img.png',
      { name: 'img.png', path: 'data/img.png', type: 'file', format: 'base64', content: 'AAAA' },
    ],
    [
      'huge.txt',
      {
        name: 'huge.txt',
        path: 'huge.txt',
        type: 'file',
        format: 'text',
        content: 'x'.repeat(70 * 1024),
      },
    ],
    ...(extraEntries ?? []),
  ]);

  const saved: { path: string; model: Partial<Contents.IModel> }[] = [];
  const reads: string[] = [];

  const contents = {
    async get(path: string, options?: Contents.IFetchOptions) {
      reads.push(path);
      const hit = files.get(path);
      if (!hit) throw new Error(`No such file: ${path}`);
      if (options?.type === 'directory' && hit.type !== 'directory') {
        return { ...hit };
      }
      return hit;
    },
    async save(path: string, model: Partial<Contents.IModel>) {
      saved.push({ path, model });
      files.set(path, { name: path.split('/').pop() ?? path, path, ...model });
      return files.get(path)!;
    },
  };
  return { contents: contents as unknown as Contents.IManager, files, saved, reads };
}

interface MockSocketHandle {
  sendFrame(frame: unknown[]): void;
  close(): void;
  sent: string[];
}

interface FakeTerminalServerBehavior {
  /** HTTP status for `GET /api/terminals` and `POST /api/terminals` (default: 200). */
  status?: number;
  /** Override the terminal name returned by `POST /api/terminals`. */
  terminalName?: string;
  /** Optional hook to delay or intercept `POST /api/terminals`. */
  beforeCreate?: () => Promise<void>;
  /** Handles the initial command script sent over WebSocket `["stdin", script]`. */
  onCommand?: (rawScript: string, socket: MockSocketHandle, token: string) => void;
}

function fakeTerminalServer(behavior: FakeTerminalServerBehavior = {}) {
  const status = behavior.status ?? 200;
  const requests: { method: string; url: string; body?: string }[] = [];
  const createdCwds: (string | undefined)[] = [];
  const deletedNames: string[] = [];
  const openedSockets: string[] = [];
  const sentFrames: string[] = [];
  let seq = 0;

  const mockFetch = async (input: RequestInfo, init?: RequestInit): Promise<Response> => {
    const req = typeof input === 'string' ? new Request(input, init) : input;
    const method = (init?.method ?? req.method ?? 'GET').toUpperCase();
    const url = req.url;
    const bodyText =
      typeof init?.body === 'string'
        ? init.body
        : method === 'POST'
          ? await req
              .clone()
              .text()
              .catch(() => '')
          : undefined;
    requests.push({ method, url, ...(bodyText !== undefined ? { body: bodyText } : {}) });

    const pathname = new URL(url).pathname;
    if (method === 'GET' && pathname.endsWith('/api/terminals')) {
      if (status !== 200) {
        return new Response('Not Found', { status });
      }
      return new Response(JSON.stringify([]), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      });
    }

    if (method === 'POST' && pathname.endsWith('/api/terminals')) {
      if (behavior.beforeCreate) await behavior.beforeCreate();
      if (status !== 200) {
        return new Response('Not Found', { status });
      }
      const parsed = bodyText ? (JSON.parse(bodyText) as { cwd?: string }) : {};
      createdCwds.push(parsed.cwd);
      const name = behavior.terminalName !== undefined ? behavior.terminalName : `term-${++seq}`;
      return new Response(JSON.stringify({ name }), {
        status: 200,
        headers: { 'Content-Type': 'application/json' },
      });
    }

    const delMatch = /\/api\/terminals\/([^/]+)$/.exec(pathname);
    if (method === 'DELETE' && delMatch) {
      deletedNames.push(decodeURIComponent(delMatch[1]!));
      return new Response(null, { status: 204 });
    }

    return new Response('Not Found', { status: 404 });
  };

  class FakeWebSocket {
    readyState = 0;
    onopen: ((ev: Event) => void) | null = null;
    onmessage: ((ev: MessageEvent) => void) | null = null;
    onerror: ((ev: Event) => void) | null = null;
    onclose: ((ev: CloseEvent) => void) | null = null;
    private readonly localSent: string[] = [];

    constructor(public readonly url: string) {
      openedSockets.push(url);
      queueMicrotask(() => {
        if (this.readyState !== 0) return;
        this.readyState = 1;
        this.onopen?.(new Event('open'));
        this.emitFrame(['setup', {}]);
      });
    }

    private emitFrame(frame: unknown[]) {
      if (this.readyState !== 1) return;
      this.onmessage?.({ data: JSON.stringify(frame) } as MessageEvent);
    }

    send(data: string) {
      this.localSent.push(data);
      sentFrames.push(data);
      const parsed = JSON.parse(data) as unknown[];
      if (parsed[0] !== 'stdin' || typeof parsed[1] !== 'string') return;
      const raw = parsed[1];
      const match = /__GN_S_''([a-z0-9]+)__/.exec(raw);
      if (!match) return;
      const token = match[1]!;
      const handle: MockSocketHandle = {
        sendFrame: frame => this.emitFrame(frame),
        close: () => {
          if (this.readyState === 3) return;
          this.readyState = 3;
          this.onclose?.({} as CloseEvent);
        },
        sent: this.localSent,
      };
      // Simulate PTY echoing the typed command line (with split quotes) first.
      queueMicrotask(() => {
        this.emitFrame(['stdout', `$ ${raw}`]);
        if (behavior.onCommand) {
          behavior.onCommand(raw, handle, token);
        } else {
          this.emitFrame(['stdout', `__GN_S_${token}__\n\x1b[32mok\x1b[0m\n__GN_E_${token}:0__\n`]);
        }
      });
    }

    close() {
      this.readyState = 3;
    }
  }

  const settings = ServerConnection.makeSettings({
    baseUrl: 'http://ganymede.local:8888/',
    wsUrl: 'ws://ganymede.local:8888/',
    token: 'secret-token',
    appendToken: true,
    fetch: mockFetch as unknown as typeof fetch,
    WebSocket: FakeWebSocket as unknown as typeof WebSocket,
  });

  return { settings, requests, createdCwds, deletedNames, openedSockets, sentFrames };
}

async function runTools(
  responses: ReturnType<typeof fauxAssistantMessage>[],
  target: NotebookTarget,
  approve: Approve = async () => true,
  extensionOptions?: { shellTimeoutMs?: number; approvalPolicy?: ApprovalPolicy },
) {
  const faux = fauxProvider();
  const models = createModels();
  models.setProvider(faux.provider);
  const model = faux.getModel();
  faux.setResponses([...responses, fauxAssistantMessage(fauxText('Done.'))]);

  const { harness, root, context } = await openAgent({
    storage: new MemoryStorage(),
    models,
    model: { provider: model.provider, modelId: model.id },
    target,
    approve,
    ...extensionOptions,
  });

  const settled = await (
    await root.submit({ type: 'input', content: 'go' }, context)
  ).wait(context);
  const page = await root.entries({ order: 'ascending' }, 100, undefined, context);
  const resultModels = page.items
    .filter(entry => ToolResultEntry.is(entry))
    .map(
      entry =>
        entry.model?.[0] as {
          toolName: string;
          isError: boolean;
          content: { text: string }[];
          details?: unknown;
        },
    );
  const results = resultModels.map(m => ({
    tool: m.toolName,
    error: m.isError,
    text: m.content[0]?.text ?? '',
  }));
  const details = resultModels.map(m => m.details);
  await harness.close(context);
  return { settled, results, details };
}

describe('resolveWorkspacePath & stripAnsi', () => {
  it('normalizes relative paths, confines to root, and rejects traversal or absolute paths', () => {
    expect(resolveWorkspacePath('', { allowEmpty: true })).toEqual({ ok: true, path: '' });
    expect(resolveWorkspacePath('.', { allowEmpty: true })).toEqual({ ok: true, path: '' });
    expect(resolveWorkspacePath('a/./b/')).toEqual({ ok: true, path: 'a/b' });
    expect(resolveWorkspacePath('', { allowEmpty: true, root: 'Users/me/project' })).toEqual({
      ok: true,
      path: 'Users/me/project',
    });
    expect(resolveWorkspacePath('sub/file.txt', { root: 'Users/me/project' })).toEqual({
      ok: true,
      path: 'Users/me/project/sub/file.txt',
    });
    expect(resolveWorkspacePath('notes.txt', { root: null })).toMatchObject({ ok: false });
    expect(resolveWorkspacePath('', { allowEmpty: true, root: null })).toMatchObject({ ok: false });
    expect(resolveWorkspacePath('')).toMatchObject({ ok: false });
    expect(resolveWorkspacePath('../secret.txt')).toMatchObject({ ok: false });
    expect(resolveWorkspacePath('../secret.txt', { root: 'Users/me/project' })).toMatchObject({
      ok: false,
    });
    expect(resolveWorkspacePath('a/../../b')).toMatchObject({ ok: false });
    expect(resolveWorkspacePath('/etc/passwd')).toMatchObject({ ok: false });
    expect(resolveWorkspacePath('~/file.txt')).toMatchObject({ ok: false });
    expect(resolveWorkspacePath('a\\b')).toMatchObject({ ok: false });
    expect(resolveWorkspacePath('a\0b')).toMatchObject({ ok: false });
    expect(resolveWorkspacePath('C:/windows')).toMatchObject({ ok: false });
  });

  it('strips ANSI CSI/OSC codes and carriage returns', () => {
    expect(stripAnsi('\x1b[31merr\x1b[0m\r\n\x1b]0;title\x07ok')).toBe('err\nok');
  });
});

describe('file tools over Contents.IManager', () => {
  it('lists directories, reads and clips files, writes text/ipynb with approval, and rejects traversal', async () => {
    const notebook = YNotebook.create();
    const { contents, saved } = fakeContents();
    const asked: { name: string; arguments: Record<string, unknown> }[] = [];
    const { results } = await runTools(
      [
        call('file_list', { path: '' }),
        call('file_list', { path: '../outside' }),
        call('file_read', { path: 'notes.txt' }),
        call('file_read', { path: 'huge.txt' }),
        call('file_read', { path: 'data/img.png' }),
        call('file_read', { path: '../outside.txt' }),
        call('file_write', { path: 'out.txt', content: 'updated' }),
        call('file_write', { path: 'other.ipynb', content: '{"cells":[],"nbformat":4}' }),
        call('file_write', { path: 'broken.ipynb', content: '{not json' }),
        call('file_write', { path: '../escape.txt', content: 'bad' }),
      ],
      {
        notebook: () => notebook,
        kernel: () => null,
        contents: () => contents,
        notebookPath: () => 'demo.ipynb',
      },
      async c => {
        asked.push(c);
        return 'allow_once';
      },
    );

    expect(results[0]).toMatchObject({ tool: 'file_list', error: false });
    // Directories sorted before files.
    expect(results[0]!.text.split('\n')[0]).toContain('data/ (directory)');
    expect(results[0]!.text).toContain('notes.txt (file, 120 B)');

    expect(results[1]).toMatchObject({ tool: 'file_list', error: true });
    expect(results[1]!.text).toContain('..');

    expect(results[2]).toEqual({ tool: 'file_read', error: false, text: 'hello world' });
    expect(results[3]!.error).toBe(false);
    expect(results[3]!.text).toContain('more characters]');
    expect(results[4]).toMatchObject({ tool: 'file_read', error: true });
    expect(results[4]!.text).toContain('binary');
    expect(results[5]).toMatchObject({ tool: 'file_read', error: true });
    expect(results[5]!.text).toContain('..');

    // file_write prompts for valid paths, writes text and valid .ipynb JSON, rejects invalid JSON.
    expect(asked.map(c => [c.name, c.arguments.path])).toEqual([
      ['file_write', 'out.txt'],
      ['file_write', 'other.ipynb'],
      ['file_write', 'broken.ipynb'],
    ]);
    expect(results[6]).toMatchObject({ tool: 'file_write', error: false });
    expect(results[7]).toMatchObject({ tool: 'file_write', error: false });
    expect(results[8]).toMatchObject({ tool: 'file_write', error: true });
    expect(results[8]!.text).toMatch(/Invalid notebook JSON/i);
    // Traversal rejected before approval prompt.
    expect(results[9]).toMatchObject({ tool: 'file_write', error: true });
    expect(results[9]!.text).toContain('..');

    expect(saved).toEqual([
      { path: 'out.txt', model: { type: 'file', format: 'text', content: 'updated' } },
      {
        path: 'other.ipynb',
        model: { type: 'notebook', format: 'json', content: { cells: [], nbformat: 4 } },
      },
    ]);
  });

  it('caps file_list output at 200 entries', async () => {
    const notebook = YNotebook.create();
    const many = Array.from({ length: 205 }, (_, i) => ({
      name: `f${String(i).padStart(3, '0')}`,
      path: `many/f${String(i).padStart(3, '0')}`,
      type: 'file',
      size: 10,
    }));
    const { contents } = fakeContents([
      ['many', { name: 'many', path: 'many', type: 'directory', format: 'json', content: many }],
    ]);

    const { results } = await runTools([call('file_list', { path: 'many' })], {
      notebook: () => notebook,
      kernel: () => null,
      contents: () => contents,
    });

    expect(results[0]).toMatchObject({ tool: 'file_list', error: false });
    expect(results[0]!.text).toContain('f000 (file, 10 B)');
    expect(results[0]!.text).toContain('f199 (file, 10 B)');
    expect(results[0]!.text).not.toContain('f200');
    expect(results[0]!.text).toContain('[... 5 more entries]');
  });

  it('confines file_list, file_read, and file_write strictly under workspaceRoot (Mac / server) and refuses open notebook overwrite', async () => {
    const notebook = YNotebook.create();
    const { contents, saved, reads } = fakeContents([
      [
        'Users/me/project',
        {
          name: 'project',
          path: 'Users/me/project',
          type: 'directory',
          format: 'json',
          content: [
            { name: 'nb.ipynb', path: 'Users/me/project/nb.ipynb', type: 'notebook', size: 1024 },
            { name: 'readme.md', path: 'Users/me/project/readme.md', type: 'file', size: 42 },
          ],
        },
      ],
      [
        'Users/me/project/readme.md',
        {
          name: 'readme.md',
          path: 'Users/me/project/readme.md',
          type: 'file',
          format: 'text',
          content: '# Project',
        },
      ],
      [
        'Users/me/.ssh/id_rsa',
        {
          name: 'id_rsa',
          path: 'Users/me/.ssh/id_rsa',
          type: 'file',
          format: 'text',
          content: 'PRIVATE KEY',
        },
      ],
    ]);

    const asked: string[] = [];
    const { results } = await runTools(
      [
        call('file_list', { path: '' }),
        call('file_read', { path: 'readme.md' }),
        // Relative path attempting to read a Mac secret on a `/` server stays confined under workspaceRoot!
        call('file_read', { path: 'Users/me/.ssh/id_rsa' }),
        call('file_list', { path: '../.ssh' }),
        // Refuses overwriting the currently open notebook without even prompting approval.
        call('file_write', { path: 'nb.ipynb', content: '{"cells":[]}' }),
        // Declining file_write blocks the write.
        call('file_write', { path: 'new.txt', content: 'blocked' }),
        // Approving file_write writes strictly under workspaceRoot.
        call('file_write', { path: 'ok.txt', content: 'allowed' }),
      ],
      {
        notebook: () => notebook,
        kernel: () => null,
        contents: () => contents,
        workspaceRoot: () => 'Users/me/project',
        notebookPath: () => 'Users/me/project/nb.ipynb',
      },
      async c => {
        asked.push(`${c.name}:${String(c.arguments.path)}`);
        return c.arguments.path === 'ok.txt' ? 'allow_once' : 'deny';
      },
    );

    expect(results[0]).toMatchObject({ tool: 'file_list', error: false });
    expect(results[0]!.text).toContain('readme.md');
    expect(results[1]).toEqual({ tool: 'file_read', error: false, text: '# Project' });
    expect(results[2]).toMatchObject({ tool: 'file_read', error: true });
    expect(results[2]!.text).not.toContain('PRIVATE KEY');
    // Confirmed Contents API was only queried inside Users/me/project, never Users/me/.ssh/id_rsa.
    expect(reads).not.toContain('Users/me/.ssh/id_rsa');
    expect(reads).toContain('Users/me/project/Users/me/.ssh/id_rsa');

    expect(results[3]).toMatchObject({ tool: 'file_list', error: true });
    expect(results[3]!.text).toContain('..');

    expect(results[4]).toMatchObject({ tool: 'file_write', error: true });
    expect(results[4]!.text).toContain('notebook_edit');

    expect(results[5]).toMatchObject({ tool: 'file_write', error: true });
    expect(results[5]!.text).toContain('declined');

    expect(results[6]).toMatchObject({ tool: 'file_write', error: false });
    expect(results[6]!.text).toContain('ok.txt');
    expect(saved).toEqual([
      {
        path: 'Users/me/project/ok.txt',
        model: { type: 'file', format: 'text', content: 'allowed' },
      },
    ]);
    expect(asked).toEqual(['file_write:new.txt', 'file_write:ok.txt']);
  });

  it('refuses all file tools when workspaceRoot is null (Mac / server with no folder)', async () => {
    const notebook = YNotebook.create();
    const { contents, reads, saved } = fakeContents();
    const approve = vi.fn(async () => true);

    const { results } = await runTools(
      [
        call('file_list', { path: '' }),
        call('file_read', { path: 'notes.txt' }),
        call('file_write', { path: 'out.txt', content: 'nope' }),
      ],
      {
        notebook: () => notebook,
        kernel: () => null,
        contents: () => contents,
        workspaceRoot: () => null,
      },
      approve,
    );

    expect(results.every(r => r.error)).toBe(true);
    expect(results[0]!.text).toMatch(/unavailable/i);
    expect(reads).toEqual([]);
    expect(saved).toEqual([]);
    expect(approve).not.toHaveBeenCalled();
  });
});

describe('kernel_execute records the kernel language it ran in (#1146)', () => {
  it('puts the notebook language in the result details, and none when the notebook names none', async () => {
    const notebook = YNotebook.create();
    notebook.setMetadata('language_info', { name: 'Python' });
    const { kernel } = fakeKernel();
    const target = { notebook: () => notebook, kernel: () => kernel };

    const first = await runTools([call('kernel_execute', { code: '1 + 1' })], target);
    expect(first.results[0]).toMatchObject({ tool: 'kernel_execute', error: false });
    expect(first.details[0]).toEqual({ kernelLanguage: 'python' });

    // The language at the time of the call, not a value fixed when the agent opened.
    notebook.setMetadata('language_info', { name: 'typescript' });
    const second = await runTools([call('kernel_execute', { code: '2 + 2' })], target);
    expect(second.details[0]).toEqual({ kernelLanguage: 'typescript' });

    notebook.deleteMetadata('language_info');
    const third = await runTools([call('kernel_execute', { code: '3 + 3' })], target);
    expect(third.results[0]).toMatchObject({ tool: 'kernel_execute', error: false });
    expect(third.details[0]).toBeUndefined();
  });

  it('takes the running kernel language over notebook metadata that has not caught up', async () => {
    const notebook = YNotebook.create();
    notebook.setMetadata('language_info', { name: 'python' });
    const { kernel } = fakeKernel();
    // The notebook was just switched to a TypeScript kernel; its metadata still says Python.
    Object.assign(kernel, {
      info: Promise.resolve({ language_info: { name: 'TypeScript' } }),
    });
    const { details } = await runTools([call('kernel_execute', { code: '1' })], {
      notebook: () => notebook,
      kernel: () => kernel,
    });
    expect(details[0]).toEqual({ kernelLanguage: 'typescript' });

    // A kernel_info failure falls back to the metadata.
    Object.assign(kernel, { info: Promise.reject(new Error('dead')) });
    (kernel.info as Promise<unknown>).catch(() => {});
    const fallback = await runTools([call('kernel_execute', { code: '2' })], {
      notebook: () => notebook,
      kernel: () => kernel,
    });
    expect(fallback.details[0]).toEqual({ kernelLanguage: 'python' });
  });

  it('falls back to metadata when kernel_info never answers, after the wait or on abort', async () => {
    const notebook = YNotebook.create();
    notebook.setMetadata('language_info', { name: 'python' });
    const { kernel } = fakeKernel();
    Object.assign(kernel, { info: new Promise(() => {}) });

    expect(await runningKernelLanguage(kernel, undefined, 10)).toBeUndefined();

    const controller = new AbortController();
    const pending = runningKernelLanguage(kernel, controller.signal, 60_000);
    controller.abort();
    expect(await pending).toBeUndefined();

    // Through the tool: the run goes ahead with the notebook's language once the wait ends.
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
    try {
      const running = runTools([call('kernel_execute', { code: '1' })], {
        notebook: () => notebook,
        kernel: () => kernel,
      });
      await vi.advanceTimersByTimeAsync(KERNEL_INFO_WAIT_MS);
      vi.useRealTimers();
      const { results, details } = await running;
      expect(results[0]).toMatchObject({ tool: 'kernel_execute', error: false });
      expect(details[0]).toEqual({ kernelLanguage: 'python' });
    } finally {
      vi.useRealTimers();
    }
  });

  it('records the language on a call that fails for want of a kernel', async () => {
    const notebook = YNotebook.create();
    notebook.setMetadata('kernelspec', {
      name: 'deno',
      display_name: 'Deno',
      language: 'TypeScript',
    });
    const { details, results } = await runTools([call('kernel_execute', { code: 'x' })], {
      notebook: () => notebook,
      kernel: () => undefined,
    });
    expect(results[0]).toMatchObject({ tool: 'kernel_execute', error: true });
    expect(details[0]).toEqual({ kernelLanguage: 'typescript' });
  });
});

describe('shell_run over /api/terminals and per-session approval', () => {
  it('probes GET /api/terminals, executes over WebSocket, strips ANSI, handles non-zero exit, and DELETEs terminals', async () => {
    const notebook = YNotebook.create();
    const server = fakeTerminalServer({
      onCommand: (raw, socket, token) => {
        if (raw.includes('fail-cmd')) {
          socket.sendFrame(['stdout', `__GN_S_${token}__\nboom\n__GN_E_${token}:2__\n`]);
        } else {
          socket.sendFrame([
            'stdout',
            `__GN_S_${token}__\n\x1b[36mhello\x1b[0m\n__GN_E_${token}:0__\n`,
          ]);
        }
      },
    });
    const { kernel } = fakeKernel();
    const asked: string[] = [];

    const { results } = await runTools(
      [
        call('shell_run', { command: 'echo hello' }),
        call('shell_run', { command: 'fail-cmd' }),
        call('kernel_execute', { code: '1 + 1' }),
      ],
      {
        notebook: () => notebook,
        kernel: () => kernel,
        serverSettings: () => server.settings,
        cwd: () => 'work',
      },
      async c => {
        asked.push(c.name);
        return 'allow_session';
      },
    );

    // allow_session on shell_run auto-approves the second shell_run but stays scoped to
    // shell, so kernel_execute still prompts once (#1121).
    expect(asked).toEqual(['shell_run', 'kernel_execute']);
    expect(server.createdCwds).toEqual(['work', 'work']);
    expect(server.deletedNames).toEqual(['term-1', 'term-2']);
    expect(server.openedSockets).toEqual([
      'ws://ganymede.local:8888/terminals/websocket/term-1?token=secret-token',
      'ws://ganymede.local:8888/terminals/websocket/term-2?token=secret-token',
    ]);
    // Availability probe cached after first GET /api/terminals.
    const getProbes = server.requests.filter(
      r => r.method === 'GET' && new URL(r.url).pathname.endsWith('/api/terminals'),
    );
    expect(getProbes).toHaveLength(1);

    expect(results[0]).toEqual({ tool: 'shell_run', error: false, text: 'hello' });
    expect(results[1]).toMatchObject({ tool: 'shell_run', error: true });
    expect(results[1]!.text).toContain('boom');
    expect(results[1]!.text).toContain('[exit code 2]');
    expect(results[2]).toEqual({ tool: 'kernel_execute', error: false, text: 'out:1 + 1\n' });
  });

  it('resolves immediately when the shell closes the WebSocket (onclose) or sends disconnect', async () => {
    const onCloseServer = fakeTerminalServer({
      onCommand: (_raw, socket, token) => {
        socket.sendFrame(['stdout', `__GN_S_${token}__\nbye`]);
        socket.close();
      },
    });
    const closeRes = await runShellCommand(onCloseServer.settings, 'exit 1');
    expect(closeRes.ok).toBe(false);
    expect(closeRes.text).toContain('bye');
    expect(closeRes.text).toContain('[Terminal disconnected]');
    expect(onCloseServer.deletedNames).toEqual(['term-1']);

    const disconnectFrameServer = fakeTerminalServer({
      onCommand: (_raw, socket, token) => {
        socket.sendFrame(['stdout', `__GN_S_${token}__\ngoing`]);
        socket.sendFrame(['disconnect', 1]);
      },
    });
    const frameRes = await runShellCommand(disconnectFrameServer.settings, 'exit 1');
    expect(frameRes.ok).toBe(false);
    expect(frameRes.text).toContain('going');
    expect(frameRes.text).toContain('[Terminal disconnected]');
    expect(disconnectFrameServer.deletedNames).toEqual(['term-1']);
  });

  it('times out long-running commands, sends Ctrl-C, and deletes the terminal', async () => {
    const server = fakeTerminalServer({
      onCommand: (_raw, socket, token) => {
        socket.sendFrame(['stdout', `__GN_S_${token}__\nstill running`]);
        // Never emits end marker.
      },
    });
    const res = await runShellCommand(server.settings, 'sleep 60', { timeoutMs: 25 });
    expect(res.ok).toBe(false);
    expect(res.text).toContain('still running');
    expect(res.text).toMatch(/Timed out/i);
    expect(server.sentFrames).toContain(JSON.stringify(['stdin', '\x03']));
    expect(server.deletedNames).toEqual(['term-1']);
  });

  it('deletes the created terminal without opening WebSocket when aborted during POST /api/terminals', async () => {
    const abort = new AbortController();
    let releaseCreate!: () => void;
    const createGate = new Promise<void>(resolve => {
      releaseCreate = resolve;
    });
    const server = fakeTerminalServer({
      beforeCreate: async () => {
        await createGate;
      },
    });

    const promise = runShellCommand(server.settings, 'echo late', { signal: abort.signal });
    // Wait until POST /api/terminals is in flight, then abort before it resolves.
    await vi.waitFor(() => expect(server.requests.some(r => r.method === 'POST')).toBe(true));
    abort.abort();
    releaseCreate();

    const res = await promise;
    expect(res.ok).toBe(false);
    expect(res.text).toMatch(/aborted/i);
    expect(server.openedSockets).toEqual([]);
    expect(server.deletedNames).toEqual(['term-1']);
  });

  it('aborts and deletes an in-flight shell command over WebSocket when signal aborts', async () => {
    const server = fakeTerminalServer({
      onCommand: () => {
        // Stays open until aborted.
      },
    });
    const abort = new AbortController();
    const promise = runShellCommand(server.settings, 'sleep 60', { signal: abort.signal });
    await vi.waitFor(() => expect(server.sentFrames.length).toBeGreaterThan(0));
    abort.abort();
    const res = await promise;
    expect(res.ok).toBe(false);
    expect(res.text).toContain('aborted');
    expect(server.sentFrames).toContain(JSON.stringify(['stdin', '\x03']));
    expect(server.deletedNames).toEqual(['term-1']);
  });

  it('handles 404 terminals-unavailable servers gracefully without prompting approval', async () => {
    const notebook = YNotebook.create();
    const server = fakeTerminalServer({ status: 404 });
    const approve = vi.fn(async () => true);

    expect(await probeTerminalsAvailable(server.settings)).toBe(false);
    const { results } = await runTools(
      [call('shell_run', { command: 'ls' })],
      { notebook: () => notebook, kernel: () => null, serverSettings: () => server.settings },
      approve,
    );

    expect(approve).not.toHaveBeenCalled();
    expect(results[0]).toMatchObject({ tool: 'shell_run', error: true });
    expect(results[0]!.text).toMatch(/not available/i);
    // Cached 404 means only one GET /api/terminals probe was issued.
    expect(server.requests.filter(r => r.method === 'GET')).toHaveLength(1);
    expect(server.requests.filter(r => r.method === 'POST')).toHaveLength(0);
  });

  it('rejects empty/whitespace-only commands without prompting or starting a terminal', async () => {
    const notebook = YNotebook.create();
    const server = fakeTerminalServer();
    const approve = vi.fn(async () => true);

    const direct = await runShellCommand(server.settings, '   \n\t  ');
    expect(direct.ok).toBe(false);
    expect(direct.text).toMatch(/cannot be empty/i);

    const { results } = await runTools(
      [call('shell_run', { command: '   ' })],
      { notebook: () => notebook, kernel: () => null, serverSettings: () => server.settings },
      approve,
    );

    expect(approve).not.toHaveBeenCalled();
    expect(results[0]).toMatchObject({ tool: 'shell_run', error: true });
    expect(results[0]!.text).toMatch(/cannot be empty/i);
    expect(server.createdCwds).toEqual([]);
  });

  it('re-prompts on allow_once and blocks without starting a terminal on deny', async () => {
    const notebook = YNotebook.create();
    const server = fakeTerminalServer();
    const decisions: ApproveResult[] = ['allow_once', 'deny'];
    const asked: string[] = [];

    const { results } = await runTools(
      [call('shell_run', { command: 'pwd' }), call('shell_run', { command: 'rm -rf /' })],
      { notebook: () => notebook, kernel: () => null, serverSettings: () => server.settings },
      async c => {
        asked.push(c.name);
        return decisions.shift() ?? 'deny';
      },
    );

    expect(asked).toEqual(['shell_run', 'shell_run']);
    expect(server.createdCwds).toHaveLength(1);
    expect(results[0]).toEqual({ tool: 'shell_run', error: false, text: 'ok' });
    expect(results[1]).toMatchObject({ tool: 'shell_run', error: true });
    expect(results[1]!.text).toContain('declined');
  });

  it('rejects unsafe server-returned terminal names before opening WebSocket or issuing DELETE', async () => {
    const invalidNames = [
      '.',
      '..',
      '../other',
      'a/b',
      'a\\b',
      'term\x00id',
      'term\nid',
      'term\x1fid',
      'term\x7fid',
    ];
    for (const terminalName of invalidNames) {
      const server = fakeTerminalServer({ terminalName });
      const res = await runShellCommand(server.settings, 'echo hi');
      expect(res.ok).toBe(false);
      expect(res.text).toMatch(/invalid terminal name/i);
      expect(server.openedSockets).toEqual([]);
      expect(server.requests.filter(r => r.method === 'DELETE')).toEqual([]);
    }
  });
});

describe('preamble workspace-relative cwd formatting', () => {
  async function captureSystemPrompt(target: NotebookTarget): Promise<string> {
    let captured = '';
    const faux = fauxProvider();
    const models = createModels();
    models.setProvider(faux.provider);
    const model = faux.getModel();
    faux.setResponses([
      ctx => {
        captured = ctx.messages
          .filter(m => m.role === 'system')
          .flatMap(m => {
            const base =
              typeof m.content === 'string'
                ? m.content
                : m.content.map(block => block.text).join('\n');
            const sectionTexts = Object.values(m.sections ?? {}).filter(
              (v): v is string => typeof v === 'string',
            );
            return [base, ...sectionTexts];
          })
          .filter(Boolean)
          .join('\n');
        return fauxAssistantMessage(fauxText('ok'));
      },
    ]);
    const { harness, root, context } = await openAgent({
      storage: new MemoryStorage(),
      models,
      model: { provider: model.provider, modelId: model.id },
      target,
      approve: async () => true,
    });
    await (await root.submit({ type: 'input', content: 'hi' }, context)).wait(context);
    await harness.close(context);
    return captured;
  }

  it('omits the folder prefix when cwd equals workspaceRoot and strips workspaceRoot for nested subfolders', async () => {
    const notebook = YNotebook.create();
    const { contents } = fakeContents();

    const atRoot = await captureSystemPrompt({
      notebook: () => notebook,
      kernel: () => null,
      contents: () => contents,
      workspaceRoot: () => 'Users/me/project',
      cwd: () => 'Users/me/project',
    });
    expect(atRoot).toContain('You help with the Jupyter notebook');
    // Replies are Markdown with labelled fences, so the panel can highlight
    // them (#1139).
    expect(atRoot).toContain(
      'Format replies in Markdown, and label every fenced code block with its language',
    );
    expect(atRoot).not.toContain('Users/me/project');
    expect(atRoot).not.toContain('The open notebook is in folder');

    const nested = await captureSystemPrompt({
      notebook: () => notebook,
      kernel: () => null,
      contents: () => contents,
      workspaceRoot: () => 'Users/me/project',
      cwd: () => 'Users/me/project/analysis/sub',
    });
    expect(nested).toContain('The open notebook is in folder "analysis/sub".');
    expect(nested).not.toContain('Users/me/project');

    const unscoped = await captureSystemPrompt({
      notebook: () => notebook,
      kernel: () => null,
      contents: () => contents,
      workspaceRoot: () => '',
      cwd: () => 'analysis',
    });
    expect(unscoped).toContain('The open notebook is in folder "analysis".');

    const refused = await captureSystemPrompt({
      notebook: () => notebook,
      kernel: () => null,
      contents: () => contents,
      workspaceRoot: () => null,
      cwd: () => 'Users/me/project',
    });
    expect(refused).not.toContain('Users/me/project');
    expect(refused).not.toContain('The open notebook is in folder');

    const outsideRoot = await captureSystemPrompt({
      notebook: () => notebook,
      kernel: () => null,
      contents: () => contents,
      workspaceRoot: () => 'Users/me/project',
      cwd: () => 'Users/other/secret',
    });
    expect(outsideRoot).not.toContain('Users/other/secret');
    expect(outsideRoot).not.toContain('The open notebook is in folder');
  });
});

describe('notebook_edit proposals, cell-deletion safety, and readOnly gating (#249, #839)', () => {
  it('stages edits via proposeEdit, applies accepted ones with ganymede_agent metadata, and skips rejected ones', async () => {
    const notebook = YNotebook.create();
    notebook.insertCell(0, { cell_type: 'code', source: 'const a = 1;' });
    const proposals: ProposedEditRequest[] = [];
    const decisions: EditDecision[] = ['accept', 'reject', 'accept'];
    const mutated = vi.fn();

    const { results } = await runTools(
      [
        call('notebook_edit', { op: 'replace', index: 0, source: 'const a = 2;' }),
        call('notebook_edit', { op: 'delete', index: 0 }),
        call('notebook_edit', {
          op: 'insert',
          index: 1,
          cell_type: 'markdown',
          source: '## Summary',
        }),
      ],
      {
        notebook: () => notebook,
        kernel: () => null,
        proposeEdit: async edit => {
          proposals.push(edit);
          return decisions.shift() ?? 'reject';
        },
        onNotebookMutated: mutated,
      },
    );

    expect(proposals).toHaveLength(3);
    expect(proposals[0]).toMatchObject({
      op: 'replace',
      index: 0,
      originalSource: 'const a = 1;',
      proposedSource: 'const a = 2;',
    });
    expect(proposals[1]).toMatchObject({
      op: 'delete',
      index: 0,
      originalSource: 'const a = 2;',
    });
    expect(proposals[2]).toMatchObject({
      op: 'insert',
      index: 1,
      cellType: 'markdown',
      proposedSource: '## Summary',
    });

    expect(results[0]).toMatchObject({ tool: 'notebook_edit', error: false });
    expect(results[1]).toMatchObject({ tool: 'notebook_edit', error: true });
    expect(results[1]!.text).toContain('rejected');
    expect(results[2]).toMatchObject({ tool: 'notebook_edit', error: false });

    expect(notebook.cells.map(c => c.getSource())).toEqual(['const a = 2;', '## Summary']);
    expect(notebook.cells[0]!.getMetadata(AGENT_CELL_METADATA_KEY)).toBe(true);
    expect(notebook.cells[1]!.getMetadata(AGENT_CELL_METADATA_KEY)).toBe(true);
    expect(mutated).toHaveBeenCalledTimes(2);
  });

  it('fails without mutating an unrelated cell if the target cell is deleted while awaiting proposal review', async () => {
    const notebook = YNotebook.create();
    notebook.insertCell(0, { cell_type: 'code', id: 'c0', source: 'first' });
    notebook.insertCell(1, { cell_type: 'code', id: 'c1', source: 'second' });
    notebook.insertCell(2, { cell_type: 'code', id: 'c2', source: 'third' });

    const { results } = await runTools(
      [
        call('notebook_edit', { op: 'delete', index: 0 }),
        call('notebook_edit', { op: 'replace', index: 0, source: 'overwritten!' }),
      ],
      {
        notebook: () => notebook,
        kernel: () => null,
        proposeEdit: async edit => {
          // User deletes the target cell directly before clicking Accept.
          const idx = notebook.cells.findIndex(c => c.id === edit.cellId);
          if (idx >= 0) notebook.deleteCell(idx);
          return 'accept';
        },
      },
    );

    expect(results[0]).toMatchObject({ tool: 'notebook_edit', error: true });
    expect(results[0]!.text).toMatch(/no longer exists/i);
    expect(results[1]).toMatchObject({ tool: 'notebook_edit', error: true });
    expect(results[1]!.text).toMatch(/no longer exists/i);
    // `c2` (shifted into index 0) was NEVER deleted or overwritten!
    expect(notebook.cells.map(c => [c.id, c.getSource()])).toEqual([['c2', 'third']]);
  });

  it('fails if the open notebook swaps to a different instance while awaiting proposal review', async () => {
    const nb1 = YNotebook.create();
    nb1.insertCell(0, { cell_type: 'code', id: 'c0', source: 'nb1 cell' });
    const nb2 = YNotebook.create();
    nb2.insertCell(0, { cell_type: 'code', id: 'c0', source: 'nb2 cell' });
    let active = nb1;

    const { results } = await runTools(
      [call('notebook_edit', { op: 'replace', index: 0, source: 'mutated' })],
      {
        notebook: () => active,
        kernel: () => null,
        proposeEdit: async () => {
          active = nb2;
          return 'accept';
        },
      },
    );

    expect(results[0]).toMatchObject({ tool: 'notebook_edit', error: true });
    expect(results[0]!.text).toMatch(/changed or was closed/i);
    expect(nb1.cells[0]!.getSource()).toBe('nb1 cell');
    expect(nb2.cells[0]!.getSource()).toBe('nb2 cell');
  });

  it('refuses notebook_edit and kernel_execute on readOnly notebooks while still allowing notebook_read (#839)', async () => {
    const notebook = YNotebook.create();
    notebook.insertCell(0, { cell_type: 'code', source: 'const x = 1;' });
    const { kernel, ran } = fakeKernel();
    const approve = vi.fn(async () => true);

    const { results } = await runTools(
      [
        call('notebook_read', {}),
        call('notebook_edit', { op: 'replace', index: 0, source: 'const x = 99;' }),
        call('kernel_execute', { code: 'x + 1' }),
      ],
      {
        notebook: () => notebook,
        kernel: () => kernel,
        readOnly: () => true,
      },
      approve,
    );

    expect(results[0]).toMatchObject({ tool: 'notebook_read', error: false });
    expect(results[0]!.text).toContain('const x = 1;');
    expect(results[1]).toMatchObject({ tool: 'notebook_edit', error: true });
    expect(results[1]!.text).toMatch(/read-only/i);
    expect(results[2]).toMatchObject({ tool: 'kernel_execute', error: true });
    expect(results[2]!.text).toMatch(/read-only/i);
    expect(notebook.cells[0]!.getSource()).toBe('const x = 1;');
    expect(ran).toEqual([]);
    expect(approve).not.toHaveBeenCalled();
  });
});

describe('notebook_run_cells and safety-valve enforcement (#1121)', () => {
  it('runs multiple existing cells in one batched approval via target.runCells and reports outputs', async () => {
    const notebook = YNotebook.create();
    notebook.insertCell(0, { cell_type: 'markdown', source: '# Title' });
    notebook.insertCell(1, { cell_type: 'code', source: 'const moons = [1, 2];' });
    notebook.insertCell(2, { cell_type: 'code', source: 'moons.length' });

    const runCells = vi.fn(async (indices: number[]) => ({
      ok: true,
      results: indices.map(index => ({
        index,
        cellType: 'code' as const,
        ok: true,
        output: index === 1 ? '' : '2',
      })),
    }));
    const approve = vi.fn<Approve>(async () => 'allow_once');

    const { results } = await runTools(
      [call('notebook_read', {}), call('notebook_run_cells', { indices: [1, 2] })],
      {
        notebook: () => notebook,
        kernel: () => null,
        runCells,
      },
      approve,
    );

    expect(results[0]!.text).toContain('--- cell 1 (code, unrun) ---');
    expect(approve).toHaveBeenCalledTimes(1);
    expect(approve.mock.calls[0]![0]).toMatchObject({
      name: 'notebook_run_cells',
      scope: 'kernel',
      arguments: { indices: [1, 2] },
    });
    expect(runCells).toHaveBeenCalledWith([1, 2], expect.anything());
    expect(results[1]).toMatchObject({ tool: 'notebook_run_cells', error: false });
    expect(results[1]!.text).toContain('--- cell 1 (ok) ---');
    expect(results[1]!.text).toContain('--- cell 2 (ok) ---\n2');
  });

  it('falls back to executing code cells on kernel() in order and stops on the first error', async () => {
    const notebook = YNotebook.create();
    notebook.insertCell(0, { cell_type: 'markdown', source: 'intro' });
    notebook.insertCell(1, { cell_type: 'code', source: 'good()' });
    notebook.insertCell(2, { cell_type: 'code', source: 'bad()' });
    notebook.insertCell(3, { cell_type: 'code', source: 'never()' });

    const ran: string[] = [];
    const kernel = {
      requestExecute(content: { code: string }) {
        ran.push(content.code);
        const failThis = content.code === 'bad()';
        const future: {
          onIOPub?: (msg: KernelMessage.IIOPubMessage) => void;
          done: Promise<unknown>;
        } = {
          done: Promise.resolve().then(() => {
            future.onIOPub?.({
              header: { msg_type: failThis ? 'error' : 'stream' },
              content: failThis
                ? { ename: 'Error', evalue: 'boom' }
                : { name: 'stdout', text: 'ok\n' },
            } as unknown as KernelMessage.IIOPubMessage);
            return { content: { status: failThis ? 'error' : 'ok' } };
          }),
        };
        return future;
      },
    } as unknown as Kernel.IKernelConnection;

    const { results } = await runTools(
      [call('notebook_run_cells', { indices: [0, 1, 2, 3] })],
      { notebook: () => notebook, kernel: () => kernel },
      async () => 'allow_once',
    );

    expect(ran).toEqual(['good()', 'bad()']);
    expect(results[0]).toMatchObject({ tool: 'notebook_run_cells', error: true });
    expect(results[0]!.text).toContain('--- cell 0 (ok) ---\n(markdown cell)');
    expect(results[0]!.text).toContain('--- cell 1 (ok) ---\nok');
    expect(results[0]!.text).toContain('--- cell 2 (error) ---\nError: boom');
    expect(results[0]!.text).not.toContain('cell 3');
  });

  it('interrupts the kernel and stops remaining cells when aborted mid-run in headless fallback', async () => {
    const notebook = YNotebook.create();
    notebook.insertCell(0, { cell_type: 'code', source: 'slow()' });
    notebook.insertCell(1, { cell_type: 'code', source: 'later()' });

    const makeSlowKernel = () => {
      const ran: string[] = [];
      let markCell0Started!: () => void;
      const cell0Started = new Promise<void>(resolve => {
        markCell0Started = resolve;
      });
      let resolveCell0!: (val: unknown) => void;
      const interrupt = vi.fn(async () => {
        resolveCell0({ content: { status: 'abort' } });
      });
      const kernel = {
        requestExecute(content: { code: string }) {
          ran.push(content.code);
          const future: {
            onIOPub?: (msg: KernelMessage.IIOPubMessage) => void;
            done: Promise<unknown>;
          } = {
            done: new Promise(resolve => {
              resolveCell0 = resolve;
              queueMicrotask(() => {
                future.onIOPub?.({
                  header: { msg_type: 'stream' },
                  content: { name: 'stdout', text: 'partial\n' },
                } as unknown as KernelMessage.IIOPubMessage);
                markCell0Started();
              });
            }),
          };
          return future;
        },
        interrupt,
      } as unknown as Kernel.IKernelConnection;
      return { kernel, ran, interrupt, cell0Started };
    };

    // Direct tool execution verifies `Execution aborted.` is formatted even after partial output.
    const direct = makeSlowKernel();
    const ext = createNotebookExtension(
      { notebook: () => notebook, kernel: () => direct.kernel },
      async () => 'allow_once',
    );
    const runCellsTool = ext.tools?.find(t => t.name === 'notebook_run_cells') as unknown as {
      execute: (
        args: { indices: number[] },
        api: unknown,
        ctx: { abortSignal: AbortSignal },
      ) => Promise<{ isError?: boolean; output: { text: string }[] }>;
    };
    const ac = new AbortController();
    const directPromise = runCellsTool.execute({ indices: [0, 1] }, {}, { abortSignal: ac.signal });
    await direct.cell0Started;
    ac.abort();
    const directResult = await directPromise;
    expect(direct.interrupt).toHaveBeenCalledTimes(1);
    expect(direct.ran).toEqual(['slow()']);
    expect(directResult.isError).toBe(true);
    expect(directResult.output[0]?.text).toContain('Execution aborted.');
    expect(directResult.output[0]?.text).not.toContain('cell 1');

    // End-to-end harness abort also interrupts the kernel and skips remaining cells.
    const e2e = makeSlowKernel();
    const faux = fauxProvider();
    const models = createModels();
    models.setProvider(faux.provider);
    const model = faux.getModel();
    faux.setResponses([
      call('notebook_run_cells', { indices: [0, 1] }),
      fauxAssistantMessage(fauxText('Stopped.')),
    ]);

    const { harness, root, context } = await openAgent({
      storage: new MemoryStorage(),
      models,
      model: { provider: model.provider, modelId: model.id },
      target: { notebook: () => notebook, kernel: () => e2e.kernel },
      approve: async () => 'allow_once',
    });

    const handle = await root.submit({ type: 'input', content: 'run both' }, context);
    await e2e.cell0Started;
    await root.abort(context);
    await handle.wait(context);

    const page = await root.entries({ order: 'ascending' }, 100, undefined, context);
    const toolResults = page.items
      .filter(entry => ToolResultEntry.is(entry))
      .map(entry => {
        const m = entry.model?.[0] as {
          toolName: string;
          isError: boolean;
          content: { text: string }[];
        };
        return { tool: m.toolName, error: m.isError, text: m.content[0]?.text ?? '' };
      });
    await harness.close(context);

    expect(e2e.interrupt).toHaveBeenCalledTimes(1);
    expect(e2e.ran).toEqual(['slow()']);
    expect(toolResults).toHaveLength(1);
    expect(toolResults[0]).toMatchObject({ tool: 'notebook_run_cells', error: true });
    expect(toolResults[0]!.text).toMatch(/aborted/i);
    expect(toolResults[0]!.text).not.toContain('cell 1');
  });

  it('blocks invalid or read-only notebook_run_cells calls before asking approval', async () => {
    const notebook = YNotebook.create();
    notebook.insertCell(0, { cell_type: 'code', source: '1 + 1' });
    const { kernel } = fakeKernel();
    const approve = vi.fn<Approve>(async () => 'allow_once');

    const { results } = await runTools(
      [call('notebook_run_cells', { indices: [] }), call('notebook_run_cells', { indices: [5] })],
      { notebook: () => notebook, kernel: () => kernel },
      approve,
    );
    expect(results[0]).toMatchObject({ tool: 'notebook_run_cells', error: true });
    expect(results[1]).toMatchObject({ tool: 'notebook_run_cells', error: true });
    expect(approve).not.toHaveBeenCalled();

    const ro = await runTools(
      [call('notebook_run_cells', { indices: [0] })],
      { notebook: () => notebook, kernel: () => kernel, readOnly: () => true },
      approve,
    );
    expect(ro.results[0]).toMatchObject({ tool: 'notebook_run_cells', error: true });
    expect(ro.results[0]!.text).toMatch(/read-only/i);
    expect(approve).not.toHaveBeenCalled();
  });

  it('forces one-time approval on destructive shell commands even in full auto mode', async () => {
    const notebook = YNotebook.create();
    const server = fakeTerminalServer({
      onCommand: (_raw, socket, token) => {
        socket.sendFrame(['stdout', `__GN_S_${token}__\nok\n__GN_E_${token}:0__\n`]);
      },
    });
    const policy = new ApprovalPolicy({ approvalMode: 'full', maxAutoRuns: 8 });
    const asked: { name: string; reason?: string; canContinueAuto?: boolean }[] = [];

    const { results } = await runTools(
      [
        call('shell_run', { command: 'ls -la' }),
        call('shell_run', { command: 'rm -rf tmp/' }),
        call('shell_run', { command: 'rm -rf tmp2/' }),
      ],
      { notebook: () => notebook, kernel: () => null, serverSettings: () => server.settings },
      async c => {
        asked.push({
          name: c.name,
          reason: c.safetyValve?.reason,
          canContinueAuto: c.safetyValve?.canContinueAuto,
        });
        // Even if a caller returns allow_session, destructive commands never grant bypass.
        return 'allow_session';
      },
      { approvalPolicy: policy },
    );

    expect(results.every(r => !r.error)).toBe(true);
    expect(asked).toEqual([
      { name: 'shell_run', reason: 'destructive_command', canContinueAuto: false },
      { name: 'shell_run', reason: 'destructive_command', canContinueAuto: false },
    ]);
  });

  it('pauses auto-run on untrusted notebooks until trusted', async () => {
    const notebook = YNotebook.create();
    notebook.insertCell(0, { cell_type: 'code', source: '1 + 1' });
    const { kernel } = fakeKernel();
    const policy = new ApprovalPolicy({ approvalMode: 'notebook', maxAutoRuns: 8 });
    const asked: { reason?: string; canContinueAuto?: boolean }[] = [];

    const { results } = await runTools(
      [call('notebook_run_cells', { indices: [0] }), call('kernel_execute', { code: '2 + 2' })],
      { notebook: () => notebook, kernel: () => kernel, trusted: () => false },
      async c => {
        asked.push({
          reason: c.safetyValve?.reason,
          canContinueAuto: c.safetyValve?.canContinueAuto,
        });
        return 'allow_session';
      },
      { approvalPolicy: policy },
    );

    expect(results.every(r => !r.error)).toBe(true);
    expect(asked).toEqual([
      { reason: 'untrusted_notebook', canContinueAuto: false },
      { reason: 'untrusted_notebook', canContinueAuto: false },
    ]);
  });
});

describe('notebook_read on large notebooks (#1133)', () => {
  // Shaped like the journal in the issue: 56 cells, prose between code
  // cells whose outputs are mostly SVG and HTML, about 230 KB in all.
  function largeNotebook() {
    const notebook = YNotebook.create();
    const svg = `<svg xmlns="http://www.w3.org/2000/svg">${'<rect width="1" height="1"/>'.repeat(150)}</svg>`;
    for (let i = 0; i < 56; i++) {
      if (i % 2 === 0) {
        notebook.insertCell(i, {
          cell_type: 'markdown',
          source: `## Step ${i}\n\nmarker-${i} ${'Prose about the analysis. '.repeat(30)}`,
        });
      } else {
        notebook.insertCell(i, {
          cell_type: 'code',
          source: `// marker-${i}\nconst rows${i} = load(${i});`,
          outputs: [
            {
              output_type: 'display_data',
              data: {
                'image/svg+xml': svg,
                'text/html': `<table>${'<tr><td>x</td></tr>'.repeat(200)}</table>`,
              },
              metadata: {},
            },
            ...(i === 1
              ? [{ output_type: 'stream', name: 'stdout', text: `big-${'y'.repeat(20_000)}\n` }]
              : []),
          ],
        } as never);
      }
    }
    return notebook;
  }

  it('reads every cell source across pages, with large outputs clipped and rich outputs named', async () => {
    const notebook = largeNotebook();
    const raw = JSON.stringify(notebook.toJSON()).length;
    expect(raw).toBeGreaterThan(200_000);

    const pages: string[] = [];
    let start: number | undefined = 0;
    while (start !== undefined && pages.length < 10) {
      const { results } = await runTools([call('notebook_read', { start })], {
        notebook: () => notebook,
        kernel: () => null,
      });
      expect(results[0]).toMatchObject({ tool: 'notebook_read', error: false });
      const page = results[0]!.text;
      expect(new TextEncoder().encode(page).length).toBeLessThanOrEqual(48 * 1024);
      pages.push(page);
      const next = /start: (\d+) to read on/.exec(page);
      start = next ? Number(next[1]) : undefined;
    }
    const all = pages.join('\n');
    expect(pages[0]).toMatch(/^The notebook has 56 cells/);
    for (let i = 0; i < 56; i++) expect(all).toContain(`marker-${i}`);
    // Each cell appears once across the pages.
    expect(all.match(/--- cell \d+ /g)).toHaveLength(56);
    // The SVG is named, not inlined; the long stream is clipped in its cell.
    expect(all).toContain('[image/svg+xml, text/html]');
    expect(all).not.toContain('<rect');
    expect(all).toContain('more characters of output]');
    expect(all).not.toContain('y'.repeat(1001));
  });

  it('pages a notebook larger than one page and reads on from start', async () => {
    const notebook = YNotebook.create();
    for (let i = 0; i < 40; i++) {
      notebook.insertCell(i, { cell_type: 'markdown', source: `cell-${i} ${'z'.repeat(3000)}` });
    }
    const { results } = await runTools(
      [
        call('notebook_read', {}),
        call('notebook_read', { start: 39 }),
        call('notebook_read', { start: 40 }),
      ],
      { notebook: () => notebook, kernel: () => null },
    );
    const [first, last, past] = results.map(r => r.text);
    expect(first).toMatch(/^The notebook has 40 cells; this shows cells 0 to \d+\./);
    expect(first).toMatch(
      /\[Not shown: cells \d+ to 39\. Call notebook_read with start: \d+ to read on\.\]$/,
    );
    expect(first).toContain('cell-0 ');
    expect(first).not.toContain('cell-39 ');
    expect(last).toMatch(/^The notebook has 40 cells; this shows cell 39\./);
    expect(last).toContain('cell-39 ');
    expect(last).not.toContain('Not shown');
    expect(past).toBe('The notebook has 40 cells (cells 0 to 39); there is no cell 40.');
  });

  it('clips one very long source and still shows the cells after it', async () => {
    const notebook = YNotebook.create();
    notebook.insertCell(0, { cell_type: 'code', source: 'x\n'.repeat(5000) });
    notebook.insertCell(1, { cell_type: 'markdown', source: 'after' });
    const { results } = await runTools([call('notebook_read', {})], {
      notebook: () => notebook,
      kernel: () => null,
    });
    const page = results[0]!.text;
    expect(page).toMatch(/^The notebook has 2 cells\./);
    expect(page).toContain('more characters of source]');
    expect(page).toContain('--- cell 1 (markdown) ---\nafter');
  });

  it('keeps each page within the line budget and its footer', async () => {
    const notebook = YNotebook.create();
    for (let i = 0; i < 30; i++) {
      notebook.insertCell(i, { cell_type: 'markdown', source: `lines-${i}\n${'a\n'.repeat(900)}` });
    }
    const { results } = await runTools([call('notebook_read', {})], {
      notebook: () => notebook,
      kernel: () => null,
    });
    const page = results[0]!.text;
    expect(page.split('\n').length).toBeLessThanOrEqual(1500);
    expect(page).toMatch(/Call notebook_read with start: \d+ to read on\.\]$/);
  });

  it('clips a one-line source over the character cap', async () => {
    const notebook = YNotebook.create();
    notebook.insertCell(0, { cell_type: 'code', source: `const data = "${'q'.repeat(200_000)}";` });
    notebook.insertCell(1, { cell_type: 'markdown', source: 'after' });
    const { results } = await runTools([call('notebook_read', {})], {
      notebook: () => notebook,
      kernel: () => null,
    });
    const page = results[0]!.text;
    expect(page).toContain('more characters of source]');
    expect(new TextEncoder().encode(page).length).toBeLessThanOrEqual(48 * 1024);
    expect(page).toContain('--- cell 1 (markdown) ---\nafter');
  });

  it('does not split a surrogate pair at the source cap (#1138)', async () => {
    const notebook = YNotebook.create();
    // 9,999 ASCII characters then an emoji: the cap (10,000) falls between its two halves.
    notebook.insertCell(0, { cell_type: 'code', source: `${'a'.repeat(9_999)}\u{1F600}` });
    const { results } = await runTools([call('notebook_read', {})], {
      notebook: () => notebook,
      kernel: () => null,
    });
    const page = results[0]!.text;
    expect(page).toContain(`${'a'.repeat(9_999)}\n[... 2 more characters of source]`);
    expect(page).not.toMatch(/[\uD800-\uDBFF](?![\uDC00-\uDFFF])/);
  });

  it("joins a cell's outputs with a newline and drops outputs that are only a newline (#1138)", async () => {
    const notebook = YNotebook.create();
    const stream = (text: string) => ({ output_type: 'stream', name: 'stdout', text });
    notebook.insertCell(0, {
      cell_type: 'code',
      source: 'run()',
      outputs: [stream('a'), stream('\n'), stream('b')],
    } as never);
    const { results } = await runTools([call('notebook_read', {})], {
      notebook: () => notebook,
      kernel: () => null,
    });
    expect(results[0]!.text).toContain('--- cell 0 (code, unrun) ---\nrun()\n[output]\na\nb');
  });

  it('clips each output on its own and keeps the last one, where errors are', async () => {
    const notebook = YNotebook.create();
    const stream = (text: string) => ({ output_type: 'stream', name: 'stdout', text });
    notebook.insertCell(0, {
      cell_type: 'code',
      source: 'run()',
      outputs: [
        stream('progress\n'.repeat(600)),
        stream(`${'l\n'.repeat(60)}`),
        stream('two\n'),
        stream('three\n'),
        stream('four\n'),
        { output_type: 'error', ename: 'ValueError', evalue: 'bad column', traceback: [] },
      ],
    } as never);
    const { results } = await runTools([call('notebook_read', {})], {
      notebook: () => notebook,
      kernel: () => null,
    });
    const page = results[0]!.text;
    expect(page).toContain('ValueError: bad column');
    expect(page.match(/more characters of output\]/g)).toHaveLength(2);
    // The 60-line output is cut at its line cap though it is under the character cap.
    expect(page).not.toContain('l\n'.repeat(21));
    expect(page).toContain('two');
    expect(page).toContain('[... 2 more outputs]');
    expect(page).not.toContain('three');
  });
});

describe('code tools and approval (#1151)', () => {
  it('runs code_check, code_inspect, code_complete and code_definition without asking', async () => {
    const notebook = YNotebook.create();
    notebook.insertCell(0, { cell_type: 'code', source: 'const total = 1;' });
    const kernel = {
      requestInspect: vi.fn(async () => ({
        content: { status: 'ok', found: true, data: { 'text/plain': 'const total: number' } },
      })),
      requestComplete: vi.fn(async () => ({
        content: { status: 'ok', matches: ['total'], cursor_start: 0, cursor_end: 3 },
      })),
    } as unknown as Kernel.IKernelConnection;
    const approve = vi.fn(async (): Promise<ApproveResult> => true);
    const languageService = () => ({
      check: async () => [],
      definition: async () => [{ cell: 0, start: 6, end: 11 }],
    });

    const { results } = await runTools(
      [
        call('code_check', { code: 'const n: string = 1' }),
        call('code_inspect', { code: 'const total' }),
        call('code_complete', { code: 'tot' }),
        call('code_definition', { cell: 0, line: 1, column: 7 }),
      ],
      { notebook: () => notebook, kernel: () => kernel, languageService },
      approve,
    );

    expect(results.map(result => result.tool)).toEqual([
      'code_check',
      'code_inspect',
      'code_complete',
      'code_definition',
    ]);
    expect(results.map(result => result.error)).toEqual([false, false, false, false]);
    expect(results[0]!.text).toBe('No type errors.');
    expect(results[1]!.text).toBe('const total: number');
    expect(results[2]!.text).toBe('total\nReplaces code points 0-3.');
    expect(results[3]!.text).toBe('cell 0, line 1, column 7: const total = 1;');
    expect(approve).not.toHaveBeenCalled();
  });
});
