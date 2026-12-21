// A stand-in for the Apple apps' embedded server, for the connected-machine
// tests (#701). That server mounts each machine under `/machines/{id}/` and
// forwards an allowlist of routes to it (ganymede#894); this proxy does the
// same for the e2e run: `/machines/{id}/...` goes to a second `ganymede
// serve`, with its token added and the page's cookie dropped, and everything
// else goes to the first server, which serves the build and the login cookie.
// It also lets a test take the machine away, as a network drop would, and
// can answer `GET api/collaboration/rooms` (ganymede#893) with a fixed list:
// the machine lists an agent only while an MCP session holds its room, which
// this run doesn't start. The machine's own answer is still fetched and kept
// for the test to check.
import {
  type IncomingMessage,
  type Server,
  type ServerResponse,
  createServer,
  request,
} from 'node:http';
import { type Socket, connect } from 'node:net';

export type MountProxy = {
  url: string;
  /** While down, the machine answers nothing: requests fail and sockets close. */
  setDown(down: boolean): void;
  /**
   * What a stopping `ganymede serve` does (ganymede#1135): the machine goes
   * away as in `setDown(true)`, but each open machine socket first gets a
   * close frame, code 1001 with the reason `server shutting down`.
   */
  shutdown(): void;
  /**
   * How many websocket upgrades the machine has been asked for, refused ones
   * included: a reconnect attempt shows here even while the machine is away.
   */
  upgrades(): number;
  /** Answer `api/collaboration/rooms` with this status and no body (a machine without the list); undefined restores it. */
  setRoomsStatus(status: number | undefined): void;
  /** The machine's own last answer to `api/collaboration/rooms`, before `rooms` replaced it. */
  machineRooms(): { status: number; body: unknown } | undefined;
  stop(): Promise<void>;
};

type Options = {
  port: number;
  /** The server that serves the page and the login. */
  app: URL;
  machineId: string;
  machine: URL;
  machineToken: string;
  /** Answer `api/collaboration/rooms` with this in place of the machine's list. */
  rooms?: unknown;
  /** Answer `api/collaboration/rooms` with this status and no body, as a machine older than ganymede#893 does (404). */
  roomsStatus?: number;
};

/**
 * The routes the mount forwards: ganymede-gateway's `mount::route`. Anything
 * else under `/machines/{id}/` is refused ('malformed' for a bad path,
 * 'not-allowed' for a route off the list).
 */
export function routeAllowed(rest: string): 'ok' | 'malformed' | 'not-allowed' {
  const path = rest.split(/[?#]/)[0];
  const raw = path.split('/');
  const segs: string[] = [];
  for (let i = 0; i < raw.length; i++) {
    if (raw[i] === '') {
      if (i === raw.length - 1 && i > 0) continue;
      return 'malformed';
    }
    let seg: string;
    try {
      seg = decodeURIComponent(raw[i]);
    } catch {
      return 'malformed';
    }
    if (seg === '.' || seg === '..' || /[/\\\0]/.test(seg)) return 'malformed';
    segs.push(seg);
  }
  const [a, b, c] = segs;
  if (a === 'api' && b === 'status' && segs.length === 2) return 'ok';
  if (a === 'api' && b === 'me' && segs.length === 2) return 'ok';
  if (a === 'api' && b === 'notebooks' && c === 'run' && segs.length === 3) return 'ok';
  if (a === 'api' && b === 'events' && c === 'subscribe' && segs.length === 3) return 'ok';
  if (a === 'api' && b === 'nbconvert' && segs.length === 2) return 'ok';
  if (a === 'files' || a === 'nbconvert') return 'ok';
  if (a === 'api' && ['contents', 'collaboration', 'fileid', 'kernels'].includes(b ?? ''))
    return 'ok';
  if (a === 'api' && ['sessions', 'kernelspecs', 'terminals'].includes(b ?? '')) return 'ok';
  if (a === 'api' && b === 'metrics' && c === 'v1' && segs[3] === 'kernel_usage') return 'ok';
  if (a === 'terminals' && b === 'websocket' && segs.length === 3) return 'ok';
  return 'not-allowed';
}

export async function startMountProxy(o: Options): Promise<MountProxy> {
  const prefix = `/machines/${o.machineId}/`;
  let down = false;
  let upgrades = 0;
  let roomsStatus = o.roomsStatus;
  let machineRooms: { status: number; body: unknown } | undefined;
  const sockets = new Set<Socket>();
  /** The page's side of the machine's sockets, which a close frame goes down. */
  const clients = new Set<Socket>();

  /** The path on the machine, or undefined for a path that isn't the mount's. */
  const mounted = (url: string): string | undefined =>
    url.startsWith(prefix) ? '/' + url.slice(prefix.length) : undefined;

  /** What the machine gets: no cookie, referer or page origin, but its own token. */
  const machineHeaders = (req: IncomingMessage) => {
    const headers: Record<string, string | string[] | undefined> = { ...req.headers };
    delete headers.cookie;
    delete headers.referer;
    delete headers['x-xsrftoken'];
    headers.host = o.machine.host;
    headers.origin = o.machine.origin;
    headers.authorization = `token ${o.machineToken}`;
    return headers;
  };

  const server: Server = createServer((req: IncomingMessage, res: ServerResponse) => {
    const path = mounted(req.url ?? '');
    const target = path === undefined ? o.app : o.machine;
    if (path !== undefined) {
      const verdict = routeAllowed(path.slice(1));
      if (verdict !== 'ok') {
        res.writeHead(verdict === 'malformed' ? 400 : 404).end('not allowed');
        return;
      }
    }
    if (path !== undefined && down) {
      res.writeHead(502).end('machine offline');
      return;
    }
    if (path?.startsWith('/api/collaboration/rooms') && roomsStatus !== undefined) {
      res.writeHead(roomsStatus).end();
      return;
    }
    const up = request(
      {
        host: target.hostname,
        port: target.port,
        method: req.method,
        path: path ?? req.url,
        headers: path === undefined ? req.headers : machineHeaders(req),
      },
      answer => {
        if (path?.startsWith('/api/collaboration/rooms') && o.rooms) {
          const chunks: Buffer[] = [];
          answer.on('data', (c: Buffer) => chunks.push(c));
          answer.on('error', () => res.headersSent || res.writeHead(502).end());
          answer.on('end', () => {
            let body: unknown;
            try {
              body = JSON.parse(Buffer.concat(chunks).toString('utf8'));
            } catch {
              body = undefined;
            }
            machineRooms = { status: answer.statusCode ?? 0, body };
            res.writeHead(200, { 'content-type': 'application/json' }).end(JSON.stringify(o.rooms));
          });
          return;
        }
        res.writeHead(answer.statusCode ?? 502, answer.headers);
        answer.pipe(res);
      },
    );
    up.on('error', () => res.headersSent || res.writeHead(502).end());
    req.pipe(up);
  });

  server.on('upgrade', (req: IncomingMessage, client: Socket, head: Buffer) => {
    const path = mounted(req.url ?? '');
    if (path !== undefined) upgrades += 1;
    if (path !== undefined && (down || routeAllowed(path.slice(1)) !== 'ok')) {
      client.destroy();
      return;
    }
    const target = path === undefined ? o.app : o.machine;
    const upstream = connect(Number(target.port), target.hostname);
    // Only the machine's sockets can be taken away: the app's stay.
    if (path !== undefined) {
      sockets.add(client);
      sockets.add(upstream);
      clients.add(client);
    }
    const headers = path === undefined ? req.headers : machineHeaders(req);
    upstream.on('connect', () => {
      const lines = Object.entries(headers).flatMap(([k, v]) =>
        v === undefined ? [] : [`${k}: ${Array.isArray(v) ? v.join(', ') : v}`],
      );
      upstream.write(`${req.method} ${path ?? req.url} HTTP/1.1\r\n${lines.join('\r\n')}\r\n\r\n`);
      if (head.length) upstream.write(head);
      client.pipe(upstream).pipe(client);
    });
    for (const s of [client, upstream]) {
      s.on('error', () => s.destroy());
      s.on('close', () => {
        sockets.delete(s);
        clients.delete(s);
        client.destroy();
        upstream.destroy();
      });
    }
  });

  await new Promise<void>(resolve => server.listen(o.port, '127.0.0.1', resolve));
  return {
    url: `http://127.0.0.1:${o.port}`,
    setDown(value) {
      down = value;
      if (value) {
        for (const s of sockets) s.destroy();
      }
    },
    shutdown() {
      down = true;
      // An unmasked close frame: FIN + opcode 0x8, a payload of the code
      // (1001 = 0x03e9) and the reason.
      const reason = Buffer.from('server shutting down');
      const frame = Buffer.concat([Buffer.from([0x88, 2 + reason.length, 0x03, 0xe9]), reason]);
      for (const s of clients) s.end(frame);
      for (const s of sockets) if (!clients.has(s)) s.destroy();
    },
    upgrades: () => upgrades,
    setRoomsStatus(value) {
      roomsStatus = value;
    },
    machineRooms: () => machineRooms,
    stop: () =>
      new Promise<void>(resolve => {
        for (const s of sockets) s.destroy();
        server.close(() => resolve());
        server.closeAllConnections();
      }),
  };
}
