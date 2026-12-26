// The server's host API (`ganymede.host.v1`) from the in-app Python kernel
// (#1277): a real `ganymede serve` opens a subshell on it and answers a call
// while the calling cell awaits. The test stands in for Swift, as
// kernel-host.spec.ts does, registering kernel.html's Python as a kernel
// provider and relaying the provider socket's frames to the page. Its own
// server, since kernel providers are off by default. Unix only, as they are.
import { type ChildProcess, spawn } from 'node:child_process';
import { mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { connect, type Socket } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import { expect, test } from '@playwright/test';
import { GANYMEDE_BIN, GANYMEDE_PORT, TOKEN } from './env';

test.skip(process.platform === 'win32', 'kernel providers need a Unix socket');

const PORT = GANYMEDE_PORT + 1;
const SERVER = `127.0.0.1:${PORT}`;

type Frame = Record<string, unknown> & { op: string };
type Message = {
  header: { msg_type: string; msg_id: string };
  parent_header: { msg_id?: string };
  content: Record<string, unknown>;
};

const PYTHON = `
import asyncio, comm

loop = asyncio.get_running_loop()
greeting, reply = loop.create_future(), loop.create_future()

def on_msg(msg):
    data = msg["content"]["data"]
    greeting.set_result(data["hello"]) if "hello" in data else reply.set_result(data)

host = comm.create_comm(target_name="ganymede.host.v1")
host.on_msg(on_msg)
hello = await asyncio.wait_for(greeting, 30)
host.send({"id": "1", "method": "notebooks.read", "params": {"path": hello["notebook"]}})
answer = await asyncio.wait_for(reply, 30)
print("read", hello["notebook"], answer["result"]["notebook"]["cells"][0]["source"])
`;

let dir: string;
let server: ChildProcess;
let provider: Socket;

/** Waits for `find` to return something. */
async function until<T>(find: () => T | undefined, what: string): Promise<T> {
  await expect.poll(() => find() !== undefined, { message: what, timeout: 60_000 }).toBe(true);
  return find()!;
}

/** The server's provider socket, from its info file. */
function providerSocket(): string | undefined {
  try {
    const runtime = join(dir, 'runtime');
    const info = readdirSync(runtime).find(f => /^jpserver-\d+\.json$/.test(f));
    return info
      ? (JSON.parse(readFileSync(join(runtime, info), 'utf8')) as Record<string, string>)
          .kernel_providers_socket
      : undefined;
  } catch {
    return undefined;
  }
}

async function api(path: string, body?: unknown): Promise<Record<string, unknown>> {
  const res = await fetch(`http://${SERVER}/api/${path}`, {
    method: body ? 'POST' : 'GET',
    headers: { Authorization: `token ${TOKEN}`, 'Content-Type': 'application/json' },
    body: body ? JSON.stringify(body) : undefined,
  });
  expect(res.ok, `${path}: ${res.status}`).toBe(true);
  return (await res.json()) as Record<string, unknown>;
}

test.beforeAll(async () => {
  // A short path: the socket's has a limit.
  dir = mkdtempSync(join(tmpdir(), 'gk-'));
  const config = join(dir, 'ganymede.toml');
  writeFileSync(config, '[kernel_providers]\nenabled = true\n');
  const notebook = {
    cells: [{ cell_type: 'markdown', id: 'a', metadata: {}, source: 'Callisto' }],
    metadata: {},
    nbformat: 4,
    nbformat_minor: 5,
  };
  writeFileSync(join(dir, 'own.ipynb'), JSON.stringify(notebook));
  server = spawn(
    GANYMEDE_BIN,
    ['serve', '--own-server', '--config', config, '--port', String(PORT), '--token', TOKEN]
      .concat(['--root-dir', dir, '--notary-dir', join(dir, 'notary')])
      .concat(['--config-dir', join(dir, 'config')]),
    { stdio: 'ignore', env: { ...process.env, JUPYTER_RUNTIME_DIR: join(dir, 'runtime') } },
  );
  await until(providerSocket, 'the provider socket');
});

test.afterAll(async () => {
  provider?.destroy();
  if (server && server.exitCode === null) {
    const exited = new Promise(r => server.once('exit', r));
    server.kill('SIGTERM');
    await exited;
  }
  rmSync(dir, { recursive: true, force: true });
});

test("a Python cell calls the server's host API and awaits the answer", async ({ page }) => {
  test.setTimeout(240_000);

  const frames: Frame[] = [];
  const send = (frame: Frame) => provider.write(`${JSON.stringify(frame)}\n`);
  let ready = false;
  await page.exposeFunction('toSwift', (m: Frame & { kernel: string; run: number }) => {
    if (m.op === 'ready') ready = true;
    if (m.op === 'message') {
      send({
        op: 'deliver',
        kernel_id: m.kernel,
        channel: m.channel,
        msg: JSON.parse(m.json as string),
      });
    }
  });
  await page.addInitScript(`window.webkit = { messageHandlers: {
    kernelHost: { postMessage: m => window.toSwift(JSON.parse(JSON.stringify(m))) },
  } };`);
  await page.goto('/kernel.html');
  await until(() => ready || undefined, 'kernel.html');

  provider = connect(providerSocket()!);
  const deliver = (m: unknown) =>
    page.evaluate(
      msg =>
        (
          window as unknown as { ganymedeKernelHost: { deliver(m: unknown): void } }
        ).ganymedeKernelHost.deliver(msg),
      m,
    );
  let toPage = Promise.resolve();
  createInterface({ input: provider }).on('line', line => {
    const frame = JSON.parse(line) as Frame;
    frames.push(frame);
    const kernel = frame.kernel_id as string;
    toPage = toPage.then(async () => {
      if (frame.op === 'start') {
        await deliver({ kernel, op: 'start', run: 1, name: 'python' });
        send({ op: 'started', kernel_id: kernel });
      } else if (frame.op === 'send') {
        const json = JSON.stringify(frame.msg);
        await deliver({ kernel, op: 'send', channel: frame.channel, json });
      }
    });
  });
  send({ op: 'hello', token: TOKEN });
  send({
    op: 'register',
    spec: { name: 'e2e-python', display_name: 'E2E Python', language: 'python' },
  });
  await until(() => frames.find(f => f.op === 'registered'), 'registration');

  const session = await api('sessions', {
    path: 'own.ipynb',
    name: 'own.ipynb',
    type: 'notebook',
    kernel: { name: 'e2e-python' },
  });
  const kernelId = (session.kernel as { id: string }).id;
  const ws = new WebSocket(
    `ws://${SERVER}/api/kernels/${kernelId}/channels?session_id=e2e&token=${TOKEN}`,
  );
  const received: Message[] = [];
  ws.onmessage = e => received.push(JSON.parse(e.data as string) as Message);
  await new Promise(resolve => (ws.onopen = resolve));
  const mine = (id: string) => received.filter(m => m.parent_header.msg_id === id);
  const execute = async (
    id: string,
    code: string,
    expected: Record<string, unknown> = { status: 'ok' },
  ) => {
    const header = {
      msg_id: id,
      msg_type: 'execute_request',
      session: 'e2e',
      username: '',
      date: new Date().toISOString(),
      version: '5.3',
    };
    const content = {
      code,
      silent: false,
      store_history: true,
      user_expressions: {},
      allow_stdin: false,
      stop_on_error: true,
    };
    ws.send(JSON.stringify({ channel: 'shell', header, parent_header: {}, metadata: {}, content }));
    const reply = await until(
      () => mine(id).find(m => m.header.msg_type === 'execute_reply'),
      `cell ${id} to finish`,
    );
    expect(reply.content, JSON.stringify(reply.content)).toMatchObject(expected);
  };

  // Python has no `ganymede.host.v1` target, so it closes the comm the server
  // opens as the kernel starts. Let that pass: until it has, the server turns
  // a second one away.
  await execute('warm-up', 'import comm');
  await execute('run', PYTHON);
  const printed = mine('run')
    .filter(m => m.header.msg_type === 'stream')
    .map(m => m.content.text)
    .join('');
  expect(printed).toContain('read own.ipynb Callisto');
  // Messages on a subshell, as widgets' and the server's are, send their own
  // busy and idle beside a running cell: the server must still call the kernel
  // busy, and what the cell prints afterwards must still be its own.
  const sendOn = (
    channel: string,
    id: string,
    type: string,
    content: unknown,
    subshell?: string,
  ) => {
    const header = {
      msg_id: id,
      msg_type: type,
      session: 'e2e',
      username: '',
      date: new Date().toISOString(),
      version: '5.5',
      ...(subshell ? { subshell_id: subshell } : {}),
    };
    ws.send(JSON.stringify({ channel, header, parent_header: {}, metadata: {}, content }));
  };
  const got = (id: string, type: string, state?: string) =>
    until(
      () =>
        mine(id).find(
          m => m.header.msg_type === type && (!state || m.content.execution_state === state),
        ),
      `${type} for ${id}`,
    );
  const busy = execute('busy', 'print("waiting")\nawait asyncio.sleep(10)\nprint("after")');
  await until(() => mine('busy').find(m => m.header.msg_type === 'stream'), 'the wait');
  const executionState = async () => (await api(`kernels/${kernelId}`)).execution_state;
  sendOn('control', 'subshell', 'create_subshell_request', {});
  await got('subshell', 'status', 'idle');
  const subshell = (await got('subshell', 'create_subshell_reply')).content.subshell_id as string;
  await expect.poll(executionState, { timeout: 3_000 }).toBe('busy');
  const beside: [string, unknown][] = [
    ['comm_msg', { comm_id: 'none', data: {} }],
    ['comm_info_request', {}],
    ['kernel_info_request', {}],
  ];
  for (const [type, content] of beside) {
    sendOn('shell', type, type, content, subshell);
    await got(type, 'status', 'idle');
    await expect.poll(executionState, { message: type, timeout: 3_000 }).toBe('busy');
  }
  expect(mine('busy').filter(m => m.header.msg_type === 'execute_reply')).toEqual([]);
  await busy;
  expect(
    mine('busy')
      .filter(m => m.header.msg_type === 'stream')
      .map(m => m.content.text)
      .join(''),
  ).toContain('after');
  await expect.poll(executionState).toBe('idle');

  // The server's interrupt ends a cell that awaits, and the kernel lives on.
  const waiting = execute('waiting', 'print("waiting")\nawait asyncio.sleep(600)', {
    status: 'error',
    ename: expect.stringContaining('KeyboardInterrupt') as unknown as string,
  });
  await until(() => mine('waiting').find(m => m.header.msg_type === 'stream'), 'the wait');
  const interrupted = await fetch(`http://${SERVER}/api/kernels/${kernelId}/interrupt`, {
    method: 'POST',
    headers: { Authorization: `token ${TOKEN}` },
  });
  expect(interrupted.status).toBe(204);
  await waiting;
  await execute('after', 'assert hello["notebook"] == "own.ipynb"');

  // The server keeps the host comm to itself.
  expect(received.filter(m => /^comm_(open|msg|close)$/.test(m.header.msg_type))).toEqual([]);
  ws.close();
});
