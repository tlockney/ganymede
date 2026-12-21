// End-to-end tests against an in-process stock `jupyter_server` (#706):
// serves the standard REST + events WebSocket contract while answering 404 on
// `/api/collaboration/*` (no jupyter-collaboration) and `/api/metrics/v1*`
// (no jupyter-resource-usage). Requires only the production build in `dist/`
// (no Python or `ganymede serve`).
import { createHash } from 'node:crypto';
import { existsSync, readFileSync, statSync } from 'node:fs';
import { createServer, type IncomingMessage, type Server, type ServerResponse } from 'node:http';
import type { Socket } from 'node:net';
import { dirname, extname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { expect, test } from '@playwright/test';
import { sidebarItem, toolbarMenu } from './helpers';

const HERE = dirname(fileURLToPath(import.meta.url));
const DIST = resolve(HERE, '..', 'dist');
const MACHINE_ID = 'stock-jupyter';
const MACHINE_NAME = 'JupyterBox';
const TOKEN = 'stock-jupyter-token';
const WS_GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';

const MIME_TYPES: Record<string, string> = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'text/javascript; charset=utf-8',
  '.mjs': 'text/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.svg': 'image/svg+xml',
  '.png': 'image/png',
  '.json': 'application/json; charset=utf-8',
  '.webmanifest': 'application/manifest+json; charset=utf-8',
  '.woff2': 'font/woff2',
  '.wasm': 'application/wasm',
};

type NotebookCell = {
  cell_type: 'code' | 'markdown' | 'raw';
  id?: string;
  source: string | string[];
  metadata: Record<string, unknown>;
  outputs?: unknown[];
  execution_count?: number | null;
};

type NotebookDocument = {
  nbformat: number;
  nbformat_minor: number;
  metadata: Record<string, unknown>;
  cells: NotebookCell[];
};

type StoredFile = {
  content: NotebookDocument;
  created: string;
  lastModified: string;
};

type SavedPut = {
  path: string;
  viaMount: boolean;
  content: NotebookDocument;
};

type StockJupyterServer = {
  url: string;
  puts: SavedPut[];
  requests: { method: string; path: string; status: number }[];
  reset(): void;
  stop(): Promise<void>;
};

function makeNotebook(source: string): NotebookDocument {
  return {
    nbformat: 4,
    nbformat_minor: 5,
    metadata: {
      kernelspec: {
        name: 'python3',
        display_name: 'Python 3',
        language: 'python',
      },
      language_info: { name: 'python' },
    },
    cells: [
      {
        cell_type: 'code',
        id: 'cell-1',
        source,
        metadata: {},
        outputs: [],
        execution_count: null,
      },
    ],
  };
}

function readBody(req: IncomingMessage): Promise<string> {
  return new Promise((resolveBody, rejectBody) => {
    const chunks: Buffer[] = [];
    req.on('data', (chunk: Buffer) => chunks.push(chunk));
    req.on('end', () => resolveBody(Buffer.concat(chunks).toString('utf8')));
    req.on('error', rejectBody);
  });
}

function sendJson(res: ServerResponse, status: number, body: unknown) {
  res.writeHead(status, {
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store',
  });
  res.end(JSON.stringify(body));
}

function serveStatic(pathname: string, res: ServerResponse): boolean {
  const rel = pathname === '/' ? 'index.html' : pathname.replace(/^\/+/, '');
  const full = resolve(DIST, rel);
  if (full !== DIST && !full.startsWith(`${DIST}/`)) return false;
  if (!existsSync(full) || !statSync(full).isFile()) return false;
  const contentType = MIME_TYPES[extname(full)] ?? 'application/octet-stream';
  res.writeHead(200, { 'Content-Type': contentType, 'Cache-Control': 'no-store' });
  res.end(readFileSync(full));
  return true;
}

async function startStockJupyterServer(): Promise<StockJupyterServer> {
  const started = new Date().toISOString();
  let modifiedCounter = 0;
  const nextTimestamp = () => new Date(Date.now() + ++modifiedCounter * 1_000).toISOString();

  const files = new Map<string, StoredFile>();
  const puts: SavedPut[] = [];
  const requests: { method: string; path: string; status: number }[] = [];
  const sockets = new Set<Socket>();

  const reset = () => {
    files.clear();
    puts.length = 0;
    requests.length = 0;
    const ts = nextTimestamp();
    files.set('Analysis.ipynb', {
      content: makeNotebook('answer = 1'),
      created: ts,
      lastModified: ts,
    });
    files.set('Background.ipynb', {
      content: makeNotebook('status = "ok"'),
      created: ts,
      lastModified: ts,
    });
  };
  reset();

  const mountPrefix = `/machines/${MACHINE_ID}/`;

  const respond = (
    req: IncomingMessage,
    res: ServerResponse,
    status: number,
    body: unknown,
    rawPath: string,
  ) => {
    requests.push({ method: req.method ?? 'GET', path: rawPath, status });
    sendJson(res, status, body);
  };

  const server: Server = createServer((req: IncomingMessage, res: ServerResponse) => {
    void (async () => {
      const parsed = new URL(req.url ?? '/', 'http://127.0.0.1');
      const rawPath = parsed.pathname;
      const viaMount = rawPath.startsWith(mountPrefix);
      const apiPath = viaMount ? `/${rawPath.slice(mountPrefix.length)}` : rawPath;
      const method = (req.method ?? 'GET').toUpperCase();

      if (!viaMount && !apiPath.startsWith('/api') && !apiPath.startsWith('/files')) {
        if (serveStatic(apiPath, res)) return;
        res.writeHead(404).end('Not Found');
        return;
      }

      // Stock jupyter_server has no jupyter-collaboration or jupyter-resource-usage,
      // and no Ganymede-only routes (/api/update, /api/notebooks/run, /api/host/grants).
      if (
        apiPath.startsWith('/api/collaboration/') ||
        apiPath === '/api/metrics/v1' ||
        apiPath.startsWith('/api/metrics/v1/') ||
        apiPath === '/api/update' ||
        apiPath === '/api/notebooks/run' ||
        apiPath.startsWith('/api/host/grants')
      ) {
        respond(req, res, 404, { message: 'Not Found', reason: null }, rawPath);
        return;
      }

      if (method === 'GET' && apiPath === '/api') {
        respond(req, res, 200, { version: '2.15.0' }, rawPath);
        return;
      }

      if (method === 'GET' && apiPath === '/api/status') {
        respond(
          req,
          res,
          200,
          { started, last_activity: started, connections: 0, kernels: 1 },
          rawPath,
        );
        return;
      }

      if (method === 'GET' && apiPath === '/api/me') {
        respond(
          req,
          res,
          200,
          {
            identity: {
              username: 'jupyter',
              name: 'Jupyter',
              display_name: 'Jupyter',
              initials: 'J',
              avatar_url: null,
              color: null,
            },
            permissions: {},
          },
          rawPath,
        );
        return;
      }

      if (method === 'GET' && apiPath === '/api/kernelspecs') {
        respond(
          req,
          res,
          200,
          {
            default: 'python3',
            kernelspecs: {
              python3: {
                name: 'python3',
                spec: {
                  display_name: 'Python 3',
                  language: 'python',
                  argv: ['python3'],
                  env: {},
                  metadata: {},
                  interrupt_mode: 'signal',
                },
                resources: {},
              },
            },
          },
          rawPath,
        );
        return;
      }

      const kernelModel = {
        id: 'k-stock-1',
        name: 'python3',
        last_activity: started,
        execution_state: 'idle',
        connections: 0,
      };

      if (method === 'GET' && apiPath === '/api/kernels') {
        respond(req, res, 200, [kernelModel], rawPath);
        return;
      }

      if (method === 'GET' && apiPath === '/api/sessions') {
        respond(
          req,
          res,
          200,
          [
            {
              id: 's-stock-1',
              path: 'Background.ipynb',
              name: 'Background.ipynb',
              type: 'notebook',
              kernel: kernelModel,
            },
          ],
          rawPath,
        );
        return;
      }

      if (method === 'GET' && apiPath === '/api/terminals') {
        respond(req, res, 200, [], rawPath);
        return;
      }

      if (method === 'GET' && apiPath === '/api/nbconvert') {
        respond(req, res, 200, {}, rawPath);
        return;
      }

      if (apiPath === '/api/contents' || apiPath === '/api/contents/') {
        if (method === 'GET') {
          const listing = [...files.entries()].map(([path, file]) => ({
            name: path,
            path,
            last_modified: file.lastModified,
            created: file.created,
            content: null,
            format: null,
            mimetype: null,
            size: null,
            writable: true,
            type: 'notebook',
          }));
          respond(
            req,
            res,
            200,
            {
              name: '',
              path: '',
              last_modified: started,
              created: started,
              content: listing,
              format: 'json',
              mimetype: null,
              size: null,
              writable: true,
              type: 'directory',
            },
            rawPath,
          );
          return;
        }
      }

      if (apiPath.startsWith('/api/contents/')) {
        const rest = apiPath.slice('/api/contents/'.length);
        if (rest.endsWith('/checkpoints')) {
          if (method === 'GET') {
            respond(req, res, 200, [], rawPath);
            return;
          }
          if (method === 'POST') {
            respond(req, res, 201, { id: 'cp-1', last_modified: nextTimestamp() }, rawPath);
            return;
          }
        }
        const filePath = rest
          .split('/')
          .map(seg => decodeURIComponent(seg))
          .join('/');

        if (method === 'GET') {
          const file = files.get(filePath);
          if (!file) {
            respond(
              req,
              res,
              404,
              { message: `No such file or directory: ${filePath}`, reason: null },
              rawPath,
            );
            return;
          }
          const includeContent = parsed.searchParams.get('content') !== '0';
          respond(
            req,
            res,
            200,
            {
              name: filePath.split('/').pop() ?? filePath,
              path: filePath,
              last_modified: file.lastModified,
              created: file.created,
              content: includeContent ? file.content : null,
              format: includeContent ? 'json' : null,
              mimetype: null,
              size: null,
              writable: true,
              type: 'notebook',
            },
            rawPath,
          );
          return;
        }

        if (method === 'PUT') {
          const raw = await readBody(req);
          const payload = JSON.parse(raw) as { content?: NotebookDocument };
          const existing = files.get(filePath);
          const updated: StoredFile = {
            content: payload.content ?? makeNotebook(''),
            created: existing?.created ?? nextTimestamp(),
            lastModified: nextTimestamp(),
          };
          files.set(filePath, updated);
          puts.push({ path: filePath, viaMount, content: updated.content });
          respond(
            req,
            res,
            200,
            {
              name: filePath.split('/').pop() ?? filePath,
              path: filePath,
              last_modified: updated.lastModified,
              created: updated.created,
              content: null,
              format: null,
              mimetype: null,
              size: null,
              writable: true,
              type: 'notebook',
            },
            rawPath,
          );
          return;
        }
      }

      respond(req, res, 404, { message: 'Not Found', reason: null }, rawPath);
    })().catch(err => {
      if (!res.headersSent) sendJson(res, 500, { message: String(err), reason: null });
    });
  });

  // Accept jupyter_server's /api/events/subscribe websocket cleanly so the
  // ServiceManager stays quiet; reject unknown websocket routes with 404.
  server.on('upgrade', (req: IncomingMessage, socket: Socket) => {
    const parsed = new URL(req.url ?? '/', 'http://127.0.0.1');
    const apiPath = parsed.pathname.startsWith(mountPrefix)
      ? `/${parsed.pathname.slice(mountPrefix.length)}`
      : parsed.pathname;
    const key = req.headers['sec-websocket-key'];
    if (apiPath === '/api/events/subscribe' && typeof key === 'string') {
      const accept = createHash('sha1').update(`${key}${WS_GUID}`).digest('base64');
      socket.write(
        'HTTP/1.1 101 Switching Protocols\r\n' +
          'Upgrade: websocket\r\n' +
          'Connection: Upgrade\r\n' +
          `Sec-WebSocket-Accept: ${accept}\r\n\r\n`,
      );
      sockets.add(socket);
      socket.on('close', () => sockets.delete(socket));
      socket.on('error', () => {
        sockets.delete(socket);
        socket.destroy();
      });
      return;
    }
    socket.write('HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n');
    socket.destroy();
  });

  await new Promise<void>(resolveListen => server.listen(0, '127.0.0.1', resolveListen));
  const address = server.address();
  if (!address || typeof address === 'string') {
    throw new Error('stock jupyter mock server failed to bind an ephemeral port');
  }

  return {
    url: `http://127.0.0.1:${address.port}`,
    puts,
    requests,
    reset,
    stop: () =>
      new Promise<void>(resolveClose => {
        for (const s of sockets) s.destroy();
        server.close(() => resolveClose());
        server.closeAllConnections();
      }),
  };
}

function cellSourceText(cell: NotebookCell | undefined): string {
  if (!cell) return '';
  return Array.isArray(cell.source) ? cell.source.join('') : cell.source;
}

// Block the PWA service worker so every request hits the ephemeral in-process
// mock server directly (works identically in Chromium and WebKit).
test.use({ serviceWorkers: 'block' });

let jupyter: StockJupyterServer;

test.beforeAll(async () => {
  jupyter = await startStockJupyterServer();
});

test.afterAll(async () => {
  await jupyter?.stop();
});

test.beforeEach(() => {
  jupyter.reset();
});

test('direct stock jupyter_server: lists files, opens non-live with dismissible note, edits & saves, and hides kernel usage cleanly', async ({
  page,
}) => {
  const pageErrors: Error[] = [];
  page.on('pageerror', err => pageErrors.push(err));

  await page.goto(`${jupyter.url}/?token=${TOKEN}`);

  // Files list loads and capability probe identifies a standard Jupyter server.
  await expect(sidebarItem(page, 'Analysis')).toBeVisible();
  await expect(sidebarItem(page, 'Background')).toBeVisible();
  await expect(page.locator('.sidebar-footer')).toContainText('Jupyter server');

  // Opening ConnectSheet surfaces the detected Jupyter capability note quietly.
  await page.locator('.sidebar-footer button.backend-chip').click();
  const dialog = page.getByRole('dialog', { name: 'Where should kernels run?' });
  await expect(dialog).toBeVisible();
  await expect(dialog.getByRole('status')).toContainText(
    'Connected to a Jupyter server (live editing isn’t available; edits save directly).',
  );
  await dialog.getByRole('button', { name: 'Cancel' }).click();
  await expect(dialog).toHaveCount(0);

  // Running kernel shows cleanly with no kernel memory metric (404 on metrics).
  const runningItem = page.locator('.running-item');
  await expect(runningItem).toContainText('Background');
  await expect(runningItem).toContainText('python3');
  await expect(runningItem.locator('.kernel-memory')).toHaveCount(0);

  // Opening a notebook falls back to contents API after 404 on /api/collaboration/session
  // and displays the quiet, dismissible non-live note.
  await sidebarItem(page, 'Analysis').click();
  await expect(page.locator('.jp-Cell').first()).toBeVisible();
  await expect(page.locator('.jp-Cell .cm-content').first()).toContainText('answer = 1');

  const note = page.getByRole('note', { name: 'Live editing unavailable' });
  await expect(note).toBeVisible();
  await expect(note).toContainText('Live editing isn’t available on this server');
  await expect(note).toContainText('jupyter-collaboration');

  // Dismissing hides the note.
  await note.getByRole('button', { name: 'Dismiss' }).click();
  await expect(note).toHaveCount(0);

  // Editing and saving writes back via PUT /api/contents/Analysis.ipynb.
  await page.locator('.jp-Cell .cm-content').first().click();
  await page.keyboard.press('End');
  await page.keyboard.type(' + 41');
  await page.keyboard.press('ControlOrMeta+s');

  await expect.poll(() => jupyter.puts.length).toBeGreaterThan(0);
  const lastPut = jupyter.puts.at(-1)!;
  expect(lastPut.path).toBe('Analysis.ipynb');
  expect(lastPut.viaMount).toBe(false);
  expect(cellSourceText(lastPut.content.cells[0])).toContain('41');

  // Collaboration session returned 404 as expected for stock jupyter_server.
  expect(
    jupyter.requests.some(
      r =>
        r.method === 'PUT' &&
        r.path === '/api/collaboration/session/Analysis.ipynb' &&
        r.status === 404,
    ),
  ).toBe(true);
  expect(pageErrors).toEqual([]);
});

test('connected machine stock jupyter_server: shows server-neutral Journals message, non-live editing, saving, and Journal view toggle', async ({
  page,
}) => {
  const pageErrors: Error[] = [];
  page.on('pageerror', err => pageErrors.push(err));

  await page.goto(
    `${jupyter.url}/?kernels=server&machine=${MACHINE_ID}&machine_name=${MACHINE_NAME}`,
  );

  await expect(
    page.getByRole('status', { name: `Place: ${MACHINE_NAME}, reachable` }),
  ).toBeVisible();
  await expect(sidebarItem(page, 'Analysis')).toBeVisible();
  await expect(page.locator('.sidebar-footer')).toContainText('Jupyter · 1 kernel');

  // Journals tab reports server-neutral copy when /api/collaboration/rooms answers 404.
  await page.getByRole('tab', { name: 'Journals' }).click();
  await expect(page.getByText('Journals aren’t available on this server.')).toBeVisible();

  // Running tab lists the running kernel cleanly while hiding kernel usage on 404.
  await page.getByRole('tab', { name: 'Running' }).click();
  const runningItem = page.locator('.running-item');
  await expect(runningItem).toContainText('Background');
  await expect
    .poll(() =>
      jupyter.requests.some(
        r =>
          r.path === `/machines/${MACHINE_ID}/api/metrics/v1/kernel_usage/get_usage/k-stock-1` &&
          r.status === 404,
      ),
    )
    .toBe(true);
  await expect(runningItem.locator('.kernel-memory')).toHaveCount(0);

  // Switch back to Files, open notebook, verify non-live note, edit & save via mount.
  await page.getByRole('tab', { name: 'Files' }).click();
  await sidebarItem(page, 'Analysis').click();
  await expect(page.locator('.jp-Cell').first()).toBeVisible();

  const note = page.getByRole('note', { name: 'Live editing unavailable' });
  await expect(note).toBeVisible();

  // Toggling Journal view stays graceful when open non-live.
  await toolbarMenu(page, 'More', 'View as Journal');
  await expect(page.getByRole('button', { name: 'Open as Notebook' })).toBeVisible();
  await expect(note).toHaveCount(0);
  await page.getByRole('button', { name: 'Open as Notebook' }).click();
  await expect(note).toBeVisible();

  await note.getByRole('button', { name: 'Dismiss' }).click();
  await expect(note).toHaveCount(0);

  await page.locator('.jp-Cell .cm-content').first().click();
  await page.keyboard.press('End');
  await page.keyboard.type('\nprint(answer)');
  await page.keyboard.press('ControlOrMeta+s');

  await expect.poll(() => jupyter.puts.length).toBeGreaterThan(0);
  const lastPut = jupyter.puts.at(-1)!;
  expect(lastPut.path).toBe('Analysis.ipynb');
  expect(lastPut.viaMount).toBe(true);
  expect(cellSourceText(lastPut.content.cells[0])).toContain('print(answer)');

  expect(pageErrors).toEqual([]);
});
