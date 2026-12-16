/**
 * Writes on the login cookie after the `_xsrf` cookie is gone (#1418).
 *
 * Ganymede sets `_xsrf` only on the HTML pages it serves. Under the served
 * build's service worker, navigations to `/` are answered from the precache,
 * so the server never sets it again; once it expires or is cleared, every
 * state-changing request fails with 403 "'_xsrf' argument missing". The
 * fetch below, for a cookie-authenticated same-origin connection, asks the
 * server's page for a fresh cookie when a write finds none, adds the header
 * `@jupyterlab/services` would have added, and sends the write once.
 */

/** The value of cookie `name`; the last of duplicates wins, as JupyterLab's `getCookie`. */
export function readCookie(name: string): string | undefined {
  if (typeof document === 'undefined') return undefined;
  // `document.cookie` lists duplicates most-specific path first. Take the
  // last, as `@jupyterlab/services`' `getCookie` does, so a refreshed write
  // sends the same value an ordinary one would.
  const prefix = name + '=';
  let value: string | undefined;
  for (const part of document.cookie.split(';')) {
    const trimmed = part.trim();
    if (trimmed.startsWith(prefix)) value = trimmed.slice(prefix.length);
  }
  return value;
}

const SAFE = new Set(['GET', 'HEAD', 'OPTIONS']);

let inFlight: Promise<string | undefined> | undefined;

/**
 * Fetches the page at `pageBase` so the server sets `_xsrf`, and reads the
 * cookie the browser then holds. One refresh is shared by concurrent
 * callers and forgotten once it settles. Never throws.
 *
 * The URL reaches the network under the Workbox worker: its precache
 * ignores only `utm_*`, `fbclid`, `page` and `theme` (vite.config.ts), so
 * `/?_xsrf_refresh=…`, and its directoryIndex form `/index.html?…`, is no
 * precache key; it is no navigation, so `navigateFallback` doesn't apply;
 * and no runtimeCaching pattern matches it.
 */
export function refreshXsrf(pageBase: string, send: typeof fetch): Promise<string | undefined> {
  if (inFlight) return inFlight;
  const run = (async () => {
    try {
      await send(`${pageBase}?_xsrf_refresh=${Date.now()}`, {
        credentials: 'same-origin',
        cache: 'no-store',
        headers: { Accept: 'text/html' },
      });
    } catch {
      return undefined;
    }
    // The browser's own cookie, never a value from the response.
    return readCookie('_xsrf');
  })();
  const settled = run.finally(() => {
    if (inFlight === settled) inFlight = undefined;
  });
  inFlight = settled;
  return settled;
}

/**
 * A `fetch` for `ServerConnection` settings of a cookie-authenticated
 * connection to the page's own server at `pageBase`. A write with no
 * `X-XSRFToken` (the cookie was gone when it was built) refreshes the
 * cookie first, once; reads and requests that carry the header pass
 * through. If the refresh yields nothing the write goes out unchanged and
 * the server's 403 surfaces as before.
 */
export function xsrfFetch(
  pageBase: string,
  underlying?: typeof fetch,
): (input: RequestInfo | URL, init?: RequestInit) => Promise<Response> {
  const send: typeof fetch = (input, init) => (underlying ?? globalThis.fetch)(input, init);
  return async (input, init) => {
    if (typeof document === 'undefined') return send(input, init);
    const request = input instanceof Request && !init ? input : new Request(input, init);
    if (SAFE.has(request.method.toUpperCase()) || request.headers.has('X-XSRFToken')) {
      return send(request);
    }
    // A cancelled write (the Run sheet's Cancel) stops waiting at once; the
    // shared refresh carries no caller's signal and runs on for the others.
    const token = await untilAborted(refreshXsrf(pageBase, send), request.signal);
    if (!token) return send(request);
    const headers = new Headers(request.headers);
    headers.set('X-XSRFToken', token);
    if (!headers.has('Content-Type')) headers.set('Content-Type', 'application/json');
    return send(new Request(request, { headers }));
  };
}

/** `promise`, or a rejection with the signal's reason once it aborts. */
function untilAborted<T>(promise: Promise<T>, signal: AbortSignal | null): Promise<T> {
  if (!signal) return promise;
  if (signal.aborted) return Promise.reject(signal.reason);
  return new Promise<T>((resolve, reject) => {
    const onAbort = () => reject(signal.reason);
    signal.addEventListener('abort', onAbort, { once: true });
    promise.then(
      v => {
        signal.removeEventListener('abort', onAbort);
        resolve(v);
      },
      e => {
        signal.removeEventListener('abort', onAbort);
        reject(e);
      },
    );
  });
}
