// Two-page E2E test for Pyodide in the Apple apps' kernel web view (#292):
//
// - `kernelPage` loads `/kernel.html` with the COOP/COEP headers that
//   `AppKernels.staticHeaders` configures on the Apple apps' embedded server.
//   A small local HTTP proxy in front of `ganymede serve` sends those headers
//   on the wire, as the apps' server does. Injecting them in the browser with
//   `context.route` + `route.fulfill` doesn't work in Playwright's WebKit: the
//   page becomes `crossOriginIsolated` but has no `SharedArrayBuffer`, so the
//   kernel takes the comlink worker, which can't interrupt in place, and this
//   test covers the in-place interrupt (#1198, #1311). The proxy origin also
//   serves the kernel page's contents `baseUrl`, so its requests stay
//   same-origin.
// - `uiPage` loads the real Ganymede notebook UI (`?kernels=server`).
// - The test plays Swift + the embedded server's registered-kernel bridge,
//   relaying Jupyter messages (including base64 binary widget buffers) between
//   `uiPage`'s kernel WebSocket and `kernelPage`'s `ganymedeKernelHost.deliver`
//   / `webkit.messageHandlers.kernelHost`, while `/api/contents/*` hits the
//   real `ganymede serve` running on `ROOT_DIR`.
//
// Verifies:
// 1. A notebook naming `python3` with no server Python kernel gets the
//    missing-kernelspec picker offering `"Python (Pyodide, in app)"` (not a
//    silent switch).
// 2. The toolbar shows `"Starting"` while Pyodide loads, then transitions to
//    idle once ready.
// 3. Python execution (with `numpy`) works completely offline through the relay.
// 4. An `ipywidgets.Image` widget carrying PNG binary buffers crosses
//    `coincident` -> `kernel-relay` -> WebSocket -> UI and renders as `<img>`.
// 5. Python `open()` reads and writes files in the notebook's real folder on
//    disk through the stock `ContentsManager`.
// 6. In-place `interrupt` (`SharedArrayBuffer` SIGINT preserves variables),
//    `restart` (resets state cleanly), and `stop` all work through the relay.
import { mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import http from 'node:http';
import type { AddressInfo } from 'node:net';
import { join } from 'node:path';
import { expect, type Page, type WebSocketRoute, test } from '@playwright/test';
import { GANYMEDE_URL, ROOT_DIR, TOKEN } from './env';
import { statusLine, toolbarMenu, waitForIdle } from './helpers';

const EXTERNAL_PY_HOSTS = /^https?:\/\/(cdn\.jsdelivr\.net|pypi\.org|files\.pythonhosted\.org)\//;

type Posted =
  | { op: 'ready' }
  | { op: 'owner'; kernel: string; owner: number }
  | { op: 'message'; kernel: string; run: number; channel: string; json: string }
  | { op: 'closed'; kernel: string; run: number };

interface WireMsg {
  channel?: string;
  header: {
    msg_id: string;
    msg_type: string;
    session: string;
    username: string;
    date: string;
    version: string;
  };
  parent_header: Record<string, unknown>;
  metadata: Record<string, unknown>;
  content: Record<string, unknown>;
  buffers?: string[];
}

/**
 * Encodes a Jupyter message with base64 `buffers` into the
 * `v1.kernel.websocket.jupyter.org` binary wire protocol (or default JSON when
 * `v1` is false).
 */
function encodeWsFrame(channel: string, rawJson: string, v1: boolean): string | Buffer {
  const msg = JSON.parse(rawJson) as WireMsg;
  msg.channel = channel;
  const b64Buffers = Array.isArray(msg.buffers) ? msg.buffers : [];
  if (!v1) {
    if (b64Buffers.length === 0) {
      delete msg.buffers;
      return JSON.stringify(msg);
    }
    const binaryBuffers = b64Buffers.map(b => Buffer.from(b, 'base64'));
    delete msg.buffers;
    const jsonBuf = Buffer.from(JSON.stringify(msg), 'utf8');
    const parts = [jsonBuf, ...binaryBuffers];
    const nbufs = parts.length;
    const headerBytes = 4 * (nbufs + 1);
    let total = headerBytes;
    const offsets: number[] = [];
    for (const part of parts) {
      offsets.push(total);
      total += part.byteLength;
    }
    const out = Buffer.alloc(total);
    out.writeUInt32BE(nbufs, 0);
    offsets.forEach((off, i) => out.writeUInt32BE(off, 4 * (i + 1)));
    parts.forEach((part, i) => part.copy(out, offsets[i]!));
    return out;
  }

  // v1.kernel.websocket.jupyter.org: [u64LE count][u64LE offsets...][channel][header][parent][metadata][content][buffers...]
  const parts = [
    Buffer.from(channel, 'utf8'),
    Buffer.from(JSON.stringify(msg.header), 'utf8'),
    Buffer.from(JSON.stringify(msg.parent_header ?? {}), 'utf8'),
    Buffer.from(JSON.stringify(msg.metadata ?? {}), 'utf8'),
    Buffer.from(JSON.stringify(msg.content ?? {}), 'utf8'),
    ...b64Buffers.map(b => Buffer.from(b, 'base64')),
  ];
  const offsetCount = parts.length + 1;
  let pos = 8 * (1 + offsetCount);
  const offsets: number[] = [pos];
  for (const part of parts) {
    pos += part.byteLength;
    offsets.push(pos);
  }
  const out = Buffer.alloc(pos);
  out.writeBigUInt64LE(BigInt(offsetCount), 0);
  offsets.forEach((off, i) => out.writeBigUInt64LE(BigInt(off), 8 * (i + 1)));
  parts.forEach((part, i) => part.copy(out, offsets[i]!));
  return out;
}

/** Decodes a WS frame (text JSON or `v1.kernel.websocket.jupyter.org` binary) into `{ channel, json, v1 }`. */
function decodeWsFrame(data: string | Buffer): { channel: string; json: string; v1: boolean } {
  if (typeof data === 'string') {
    const msg = JSON.parse(data) as WireMsg;
    return { channel: msg.channel ?? 'shell', json: JSON.stringify(msg), v1: false };
  }
  const offsetCount = Number(data.readBigUInt64LE(0));
  const offsets: number[] = [];
  for (let i = 0; i < offsetCount; i++) {
    offsets.push(Number(data.readBigUInt64LE(8 * (i + 1))));
  }
  const channel = data.subarray(offsets[0]!, offsets[1]!).toString('utf8');
  const header = JSON.parse(data.subarray(offsets[1]!, offsets[2]!).toString('utf8'));
  const parent_header = JSON.parse(data.subarray(offsets[2]!, offsets[3]!).toString('utf8'));
  const metadata = JSON.parse(data.subarray(offsets[3]!, offsets[4]!).toString('utf8'));
  const content = JSON.parse(data.subarray(offsets[4]!, offsets[5]!).toString('utf8'));
  const buffers: string[] = [];
  for (let i = 5; i < offsets.length - 1; i++) {
    buffers.push(data.subarray(offsets[i]!, offsets[i + 1]!).toString('base64'));
  }
  return {
    channel,
    json: JSON.stringify({ channel, header, parent_header, metadata, content, buffers }),
    v1: true,
  };
}

function makeControlMessage(msgType: string, content: Record<string, unknown>): string {
  return JSON.stringify({
    header: {
      msg_id: crypto.randomUUID(),
      msg_type: msgType,
      session: 'relay-e2e',
      username: '',
      date: new Date().toISOString(),
      version: '5.3',
    },
    parent_header: {},
    metadata: {},
    content,
    buffers: [],
  });
}

/**
 * Starts a local proxy to `GANYMEDE_URL` that adds the headers of
 * `AppKernels.staticHeaders` (apps/apple/Sources/Ganymede/AppKernels.swift):
 * COOP + COEP on `/kernel.html`, COEP on `/assets/*`. Returns its origin.
 */
async function startIsolatingProxy(): Promise<{ origin: string; close: () => Promise<void> }> {
  const target = new URL(GANYMEDE_URL);
  const server = http.createServer((req, res) => {
    const path = new URL(req.url ?? '/', 'http://proxy.invalid').pathname;
    const extra: Record<string, string> = {};
    if (path === '/kernel.html') {
      extra['cross-origin-opener-policy'] = 'same-origin';
      extra['cross-origin-embedder-policy'] = 'require-corp';
    } else if (path.startsWith('/assets/')) {
      extra['cross-origin-embedder-policy'] = 'require-corp';
    }
    const upstream = http.request(
      {
        host: target.hostname,
        port: target.port,
        method: req.method,
        path: req.url,
        headers: { ...req.headers, host: target.host },
      },
      upRes => {
        res.writeHead(upRes.statusCode ?? 502, { ...upRes.headers, ...extra });
        upRes.pipe(res);
      },
    );
    upstream.on('error', err => {
      if (!res.headersSent) res.writeHead(502);
      res.end(String(err));
    });
    req.pipe(upstream);
  });
  await new Promise<void>(resolve => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address() as AddressInfo;
  return {
    origin: `http://127.0.0.1:${port}`,
    close: () =>
      new Promise<void>(resolve => {
        server.closeAllConnections();
        server.close(() => resolve());
      }),
  };
}

async function runCell(page: Page, code: string, index: number) {
  const cell = page.locator('.jp-CodeCell').nth(index);
  await expect(cell).toBeVisible({ timeout: 30_000 });
  await cell.locator('.cm-content').click();
  await page.keyboard.insertText(code);
  await page.keyboard.press('Shift+Enter');
  return cell;
}

test('runs Pyodide through the Apple kernel web view relay: picker, loading state, binary widget, DriveFS, interrupt, restart', async ({
  context,
}) => {
  test.setTimeout(240_000);

  const subDir = join(ROOT_DIR, 'relay-sub');
  const outsideFile = join(ROOT_DIR, 'relay-outside-secret.txt');
  const nbPath = 'relay-sub/relay-py.ipynb';
  mkdirSync(subDir, { recursive: true });
  writeFileSync(join(subDir, 'hello.txt'), 'hello from ganymede disk\n', 'utf8');
  writeFileSync(outsideFile, 'DO_NOT_LEAK_OUTSIDE_FOLDER\n', 'utf8');
  writeFileSync(
    join(ROOT_DIR, nbPath),
    JSON.stringify(
      {
        nbformat: 4,
        nbformat_minor: 5,
        metadata: {
          kernelspec: { name: 'python3', display_name: 'Python 3', language: 'python' },
          language_info: { name: 'python' },
        },
        cells: [
          {
            cell_type: 'code',
            id: 'c0',
            metadata: {},
            source: '',
            outputs: [],
            execution_count: null,
          },
        ],
      },
      null,
      2,
    ),
    'utf8',
  );

  const externalRequests: string[] = [];
  await context.route(EXTERNAL_PY_HOSTS, route => {
    externalRequests.push(route.request().url());
    return route.abort();
  });

  // Page 1: the hidden kernel web view (`kernel.html`).
  const kernelPage = await context.newPage();
  const kernelApiPaths: string[] = [];
  kernelPage.on('request', req => {
    const u = new URL(req.url());
    if (u.pathname.startsWith('/api/')) {
      kernelApiPaths.push(u.pathname);
    }
  });
  let kernelReady!: () => void;
  const kernelHostReady = new Promise<void>(r => (kernelReady = r));

  interface RelaySocket {
    ws: WebSocketRoute;
    v1: boolean;
  }
  interface RelayKernel {
    id: string;
    name: string;
    run: number;
    location: string;
    executionState: string;
    sockets: Set<RelaySocket>;
  }
  interface RelaySession {
    id: string;
    path: string;
    name: string;
    type: string;
    kernelId: string;
  }

  const relayKernels = new Map<string, RelayKernel>();
  const relaySessions = new Map<string, RelaySession>();
  const binaryCommMessages: number[] = [];
  let nextRun = 0;

  const deliverToKernelPage = (m: unknown) =>
    kernelPage.evaluate(
      msg =>
        (
          window as unknown as { ganymedeKernelHost: { deliver(x: unknown): void } }
        ).ganymedeKernelHost.deliver(msg),
      m,
    );

  const kernelModel = (k: RelayKernel) => ({
    id: k.id,
    name: k.name,
    last_activity: new Date().toISOString(),
    execution_state: k.executionState,
    connections: k.sockets.size,
  });

  const sessionModel = (s: RelaySession) => ({
    id: s.id,
    path: s.path,
    name: s.name,
    type: s.type,
    kernel: kernelModel(relayKernels.get(s.kernelId)!),
  });

  await kernelPage.exposeFunction('toSwift', (m: Posted) => {
    if (m.op === 'ready') {
      kernelReady();
      return;
    }
    if (m.op !== 'message') return;
    const entry = relayKernels.get(m.kernel);
    if (!entry || entry.run !== m.run) return;
    const parsed = JSON.parse(m.json) as WireMsg;
    if (m.channel === 'iopub' && parsed.header.msg_type === 'status') {
      const state = parsed.content.execution_state;
      if (typeof state === 'string') entry.executionState = state;
    }
    if (
      (parsed.header.msg_type === 'comm_open' || parsed.header.msg_type === 'comm_msg') &&
      Array.isArray(parsed.buffers) &&
      parsed.buffers.length > 0
    ) {
      binaryCommMessages.push(parsed.buffers.length);
    }
    for (const sock of entry.sockets) {
      sock.ws.send(encodeWsFrame(m.channel, m.json, sock.v1));
    }
  });

  await kernelPage.addInitScript(`
    window.webkit = {
      messageHandlers: {
        kernelHost: { postMessage: m => window.toSwift(JSON.parse(JSON.stringify(m))) },
      },
    };
  `);

  // Mirror `AppKernels.staticHeaders` with real response headers (see the file
  // header): cross-origin isolate `/kernel.html` and `/assets/*` so Pyodide's
  // Worker gets SharedArrayBuffer, while `index.html` stays un-isolated.
  // Started right before `try`, whose `finally` closes it.
  const proxy = await startIsolatingProxy();
  try {
    await kernelPage.goto(`${proxy.origin}/kernel.html`);
    await kernelHostReady;
    expect(await kernelPage.evaluate(() => window.crossOriginIsolated)).toBe(true);
    // Without SharedArrayBuffer the kernel takes the comlink worker, which can't
    // interrupt in place, and this test covers the in-place interrupt.
    expect(await kernelPage.evaluate(() => typeof SharedArrayBuffer)).toBe('function');

    // Page 2: the real Ganymede UI (`?kernels=server`).
    const uiPage = await context.newPage();

    // Serve only the two in-app kernelspecs (mirroring an Apple device with no
    // external Python server), so a `python3` notebook triggers the missing
    // kernelspec picker offering "Python (Pyodide, in app)".
    await uiPage.route(`${GANYMEDE_URL}/api/kernelspecs*`, route =>
      route.fulfill({
        status: 200,
        contentType: 'application/json',
        body: JSON.stringify({
          default: 'cdp-browser',
          kernelspecs: {
            'cdp-browser': {
              name: 'cdp-browser',
              spec: {
                name: 'cdp-browser',
                display_name: 'TypeScript (cdp-kernel, in app)',
                language: 'typescript',
                argv: [],
                metadata: { capabilities: { device: true } },
              },
              resources: {},
            },
            python: {
              name: 'python',
              spec: {
                name: 'python',
                display_name: 'Python (Pyodide, in app)',
                language: 'python',
                argv: [],
                metadata: {},
              },
              resources: {},
            },
          },
        }),
      }),
    );

    const startRelayedKernel = async (name: string, nbApiPath: string): Promise<RelayKernel> => {
      const id = crypto.randomUUID();
      const run = ++nextRun;
      const slash = nbApiPath.lastIndexOf('/');
      const loc = slash >= 0 ? nbApiPath.slice(0, slash) : '';
      const entry: RelayKernel = {
        id,
        name,
        run,
        location: loc,
        executionState: 'starting',
        sockets: new Set(),
      };
      relayKernels.set(id, entry);
      await deliverToKernelPage({
        kernel: id,
        op: 'start',
        run,
        name,
        location: loc,
        allowPackageInstalls: true,
        ...(name === 'python' ? { contents: { baseUrl: `${proxy.origin}/`, token: TOKEN } } : {}),
      });
      return entry;
    };

    // Intercept sessions & kernels REST APIs on `uiPage` to drive `kernelPage`.
    await uiPage.route(/\/api\/sessions(?:\/|\?|$)/, async route => {
      const req = route.request();
      const url = new URL(req.url());
      const parts = url.pathname
        .replace(/^\/api\/sessions\/?/, '')
        .split('/')
        .filter(Boolean);
      if (req.method() === 'GET' && parts.length === 0) {
        return route.fulfill({
          status: 200,
          contentType: 'application/json',
          body: JSON.stringify([...relaySessions.values()].map(sessionModel)),
        });
      }
      if (req.method() === 'GET' && parts.length === 1) {
        const sess = relaySessions.get(parts[0]!);
        if (!sess) return route.fulfill({ status: 404 });
        return route.fulfill({
          status: 200,
          contentType: 'application/json',
          body: JSON.stringify(sessionModel(sess)),
        });
      }
      if (req.method() === 'POST' && parts.length === 0) {
        const body = req.postDataJSON() as {
          path: string;
          name?: string;
          type?: string;
          kernel?: { name?: string };
        };
        const kernelName = body.kernel?.name ?? 'cdp-browser';
        const k = await startRelayedKernel(kernelName, body.path);
        const sess: RelaySession = {
          id: crypto.randomUUID(),
          path: body.path,
          name: body.name ?? body.path,
          type: body.type ?? 'notebook',
          kernelId: k.id,
        };
        relaySessions.set(sess.id, sess);
        return route.fulfill({
          status: 201,
          contentType: 'application/json',
          body: JSON.stringify(sessionModel(sess)),
        });
      }
      if (req.method() === 'PATCH' && parts.length === 1) {
        const sess = relaySessions.get(parts[0]!);
        if (!sess) return route.fulfill({ status: 404 });
        const body = req.postDataJSON() as {
          path?: string;
          name?: string;
          kernel?: { name?: string };
        };
        if (body.path) sess.path = body.path;
        if (body.name) sess.name = body.name;
        if (body.kernel?.name) {
          const old = relayKernels.get(sess.kernelId);
          if (old) {
            await deliverToKernelPage({ kernel: old.id, op: 'stop' });
            relayKernels.delete(old.id);
          }
          const next = await startRelayedKernel(body.kernel.name, sess.path);
          sess.kernelId = next.id;
        }
        return route.fulfill({
          status: 200,
          contentType: 'application/json',
          body: JSON.stringify(sessionModel(sess)),
        });
      }
      if (req.method() === 'DELETE' && parts.length === 1) {
        const sess = relaySessions.get(parts[0]!);
        if (sess) {
          relaySessions.delete(sess.id);
          await deliverToKernelPage({ kernel: sess.kernelId, op: 'stop' });
          relayKernels.delete(sess.kernelId);
        }
        return route.fulfill({ status: 204 });
      }
      return route.continue();
    });

    await uiPage.route(/\/api\/kernels(?:\/|\?|$)/, async route => {
      const req = route.request();
      const url = new URL(req.url());
      const parts = url.pathname
        .replace(/^\/api\/kernels\/?/, '')
        .split('/')
        .filter(Boolean);
      if (req.method() === 'GET' && parts.length === 0) {
        return route.fulfill({
          status: 200,
          contentType: 'application/json',
          body: JSON.stringify([...relayKernels.values()].map(kernelModel)),
        });
      }
      if (parts.length === 1) {
        const k = relayKernels.get(parts[0]!);
        if (!k) return route.fulfill({ status: 404 });
        if (req.method() === 'GET') {
          return route.fulfill({
            status: 200,
            contentType: 'application/json',
            body: JSON.stringify(kernelModel(k)),
          });
        }
        if (req.method() === 'DELETE') {
          relayKernels.delete(k.id);
          await deliverToKernelPage({ kernel: k.id, op: 'stop' });
          return route.fulfill({ status: 204 });
        }
      }
      if (req.method() === 'POST' && parts.length === 2) {
        const k = relayKernels.get(parts[0]!);
        if (!k) return route.fulfill({ status: 404 });
        if (parts[1] === 'interrupt') {
          await deliverToKernelPage({
            kernel: k.id,
            op: 'send',
            channel: 'control',
            json: makeControlMessage('interrupt_request', {}),
          });
          return route.fulfill({ status: 204 });
        }
        if (parts[1] === 'restart') {
          await deliverToKernelPage({ kernel: k.id, op: 'stop' });
          k.run = ++nextRun;
          k.executionState = 'starting';
          await deliverToKernelPage({
            kernel: k.id,
            op: 'start',
            run: k.run,
            name: k.name,
            location: k.location,
            allowPackageInstalls: true,
            ...(k.name === 'python'
              ? { contents: { baseUrl: `${proxy.origin}/`, token: TOKEN } }
              : {}),
          });
          return route.fulfill({
            status: 200,
            contentType: 'application/json',
            body: JSON.stringify(kernelModel(k)),
          });
        }
      }
      return route.continue();
    });

    // Bridge `uiPage`'s kernel channels WebSocket <-> `kernelPage`.
    await uiPage.routeWebSocket(/\/api\/kernels\/([^/]+)\/channels/, ws => {
      const m = /\/api\/kernels\/([^/]+)\/channels/.exec(ws.url());
      const kernelId = m ? decodeURIComponent(m[1]!) : '';
      const entry = relayKernels.get(kernelId);
      if (!entry) {
        ws.close();
        return;
      }
      const sock: RelaySocket = { ws, v1: true };
      entry.sockets.add(sock);
      ws.onMessage(raw => {
        const { channel, json, v1 } = decodeWsFrame(raw);
        sock.v1 = v1;
        void deliverToKernelPage({ kernel: kernelId, op: 'send', channel, json });
      });
      ws.onClose(() => {
        entry.sockets.delete(sock);
      });
    });

    // Open the `python3` notebook directly.
    await uiPage.goto(
      `${GANYMEDE_URL}/?token=${TOKEN}&kernels=server&open=${encodeURIComponent(nbPath)}`,
    );
    await expect(uiPage.locator('.jp-Cell').first()).toBeVisible({ timeout: 60_000 });

    // 1. Missing-kernelspec picker: `python3` is NOT silently switched; user picks Pyodide.
    await expect(statusLine(uiPage)).toHaveAccessibleName(
      /Python 3 \(not installed\) · Choose kernel/,
      { timeout: 30_000 },
    );
    await statusLine(uiPage).click();
    const pyodideOption = uiPage.getByRole('menuitemradio', {
      name: /Python \(Pyodide, in app\)/,
    });
    await expect(pyodideOption).toBeVisible();
    await pyodideOption.click();
    await expect(statusLine(uiPage)).toHaveAccessibleName(/Python \(Pyodide, in app\)$/, {
      timeout: 30_000,
    });

    // 2 & 3. First cell run starts Pyodide: toolbar shows "Starting" while
    // Pyodide loads, then executes Python + `numpy` offline through the relay.
    const cell0 = await runCell(
      uiPage,
      'import numpy as np\nmarker = "RELAY_OK"\nint(np.arange(1, 5).sum())',
      0,
    );
    await expect(statusLine(uiPage)).toHaveAccessibleName(/Python \(Pyodide, in app\) · Starting/, {
      timeout: 15_000,
    });
    await expect(cell0.locator('.jp-OutputArea-output').filter({ hasText: '10' })).toBeVisible({
      timeout: 120_000,
    });
    await waitForIdle(uiPage, 30_000);

    // 4. Widget with binary buffers (`ipywidgets.Image` carrying real PNG bytes)
    // AND incoming UI -> Python binary `comm_open` / `comm_msg` across `coincident`.
    const cell1 = await runCell(
      uiPage,
      [
        'import base64, ipywidgets as widgets',
        'received_bin = []',
        'def _on_bin_open(comm, msg):',
        '    received_bin.append("open:" + bytes(msg["buffers"][0]).hex())',
        '    @comm.on_msg',
        '    def _on_msg(m):',
        '        received_bin.append("msg:" + bytes(m["buffers"][0]).hex())',
        'get_ipython().kernel.comm_manager.register_target("ganymede.test_bin", _on_bin_open)',
        'png = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII=")',
        'widgets.Image(value=png, format="png")',
      ].join('\n'),
      1,
    );
    const widgetImg = cell1.locator('.jp-OutputArea-output img');
    await expect(widgetImg).toBeVisible({ timeout: 60_000 });
    await expect
      .poll(() =>
        widgetImg.evaluate((el: HTMLImageElement) => el.complete && el.naturalWidth === 1),
      )
      .toBe(true);
    expect(binaryCommMessages.length).toBeGreaterThan(0);
    await waitForIdle(uiPage, 30_000);

    // Send incoming UI -> Python binary comm_open and comm_msg over the relay.
    const activeKernelId = [...relayKernels.keys()][0]!;
    const makeCommWire = (
      msgType: 'comm_open' | 'comm_msg',
      content: Record<string, unknown>,
      bytes: number[],
    ) =>
      JSON.stringify({
        header: {
          msg_id: crypto.randomUUID(),
          msg_type: msgType,
          session: 'relay-e2e',
          username: '',
          date: new Date().toISOString(),
          version: '5.3',
        },
        parent_header: {},
        metadata: {},
        content,
        buffers: [Buffer.from(bytes).toString('base64')],
      });
    await deliverToKernelPage({
      kernel: activeKernelId,
      op: 'send',
      channel: 'shell',
      json: makeCommWire(
        'comm_open',
        { comm_id: 'bin-comm-1', target_name: 'ganymede.test_bin', data: {} },
        [0x89, 0x50, 0x4e, 0x47, 0x00, 0xff, 0x2a],
      ),
    });
    await deliverToKernelPage({
      kernel: activeKernelId,
      op: 'send',
      channel: 'shell',
      json: makeCommWire(
        'comm_msg',
        { comm_id: 'bin-comm-1', data: { kind: 'update' } },
        [0xde, 0xad, 0xbe, 0xef, 0x01],
      ),
    });

    // 5. Confined File I/O via stock `ContentsManager` chrooted to `relay-sub/`:
    // verifies incoming binary comms arrived intact, reads/writes in `/drive`,
    // proves raw DriveFS RPC works for an in-folder file (positive control),
    // and confirms parent/API traversal escapes are blocked without DataCloneError.
    const cell2 = await runCell(
      uiPage,
      [
        'import js, os, pyodide_js',
        'from pyodide.ffi import jsnull, to_js',
        'content = open("hello.txt").read().strip()',
        'with open("from-pyodide.txt", "w") as f:',
        '    f.write("written via relay:" + content)',
        'api = pyodide_js.FS.lookupPath("/drive").node.mount.type.API',
        'def _rpc_get(p):',
        '    req = to_js({"method": "get", "path": p}, dict_converter=js.Object.fromEntries)',
        '    return api.request(req)',
        'ok_res = _rpc_get("hello.txt")',
        'assert ok_res not in (None, jsnull) and ok_res.content.strip() == "hello from ganymede disk", f"positive control failed: {ok_res!r}"',
        'parent_res = _rpc_get("../relay-outside-secret.txt")',
        'api_res = _rpc_get("../kernels")',
        'joined_bin = ",".join(received_bin)',
        'f"{os.getcwd()}|{content}|{joined_bin}|ok={ok_res not in (None, jsnull)}|parent={parent_res not in (None, jsnull)}|api={api_res not in (None, jsnull)}"',
      ].join('\n'),
      2,
    );
    await expect(
      cell2.locator('.jp-OutputArea-output').filter({
        hasText:
          '/drive|hello from ganymede disk|open:89504e4700ff2a,msg:deadbeef01|ok=True|parent=False|api=False',
      }),
    ).toBeVisible({ timeout: 60_000 });
    await waitForIdle(uiPage, 30_000);
    expect(readFileSync(join(subDir, 'from-pyodide.txt'), 'utf8')).toBe(
      'written via relay:hello from ganymede disk',
    );
    expect(kernelApiPaths).toContain('/api/contents/relay-sub/hello.txt');
    expect(kernelApiPaths.some(p => p.includes('relay-outside-secret'))).toBe(false);
    expect(kernelApiPaths.some(p => p.startsWith('/api/kernels'))).toBe(false);

    // 6. In-place interrupt via SharedArrayBuffer preserves variables.
    const cell3 = await runCell(uiPage, 'print("LOOPING", flush=True)\nwhile True:\n    pass', 3);
    await expect(cell3.locator('.jp-OutputArea-output').filter({ hasText: 'LOOPING' })).toBeVisible(
      { timeout: 30_000 },
    );
    const interruptBtn = uiPage
      .locator('.toolbar')
      .getByRole('button', { name: 'Interrupt', exact: true });
    await expect(interruptBtn).toBeEnabled({ timeout: 15_000 });
    await interruptBtn.click();
    await expect(
      cell3.locator('.jp-OutputArea-output').filter({ hasText: /KeyboardInterrupt/ }),
    ).toBeVisible({ timeout: 30_000 });
    await waitForIdle(uiPage, 30_000);

    const cell4 = await runCell(uiPage, 'marker', 4);
    await expect(
      cell4.locator('.jp-OutputArea-output').filter({ hasText: 'RELAY_OK' }),
    ).toBeVisible({ timeout: 30_000 });
    await waitForIdle(uiPage, 30_000);

    // 7. Restart through the relay resets Python state cleanly.
    await uiPage.keyboard.press('Escape');
    await toolbarMenu(uiPage, 'More run actions', 'Restart Kernel');
    await expect(statusLine(uiPage)).toHaveAccessibleName(/Python \(Pyodide, in app\)$/, {
      timeout: 120_000,
    });
    const cell5 = await runCell(
      uiPage,
      'print("marker_present" if "marker" in globals() else "marker_cleared")',
      5,
    );
    await expect(
      cell5.locator('.jp-OutputArea-output').filter({ hasText: 'marker_cleared' }),
    ).toBeVisible({ timeout: 60_000 });

    expect(externalRequests).toEqual([]);
    await uiPage.close();
  } finally {
    await kernelPage.close();
    await proxy.close();
    rmSync(subDir, { recursive: true, force: true, maxRetries: 5, retryDelay: 50 });
    rmSync(outsideFile, { force: true });
  }
});
