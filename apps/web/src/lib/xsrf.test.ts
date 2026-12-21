import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { readCookie, refreshXsrf, xsrfFetch } from './xsrf';

const BASE = 'http://localhost:3000/';

function clearCookies() {
  for (const c of document.cookie.split(';')) {
    const name = c.split('=')[0]!.trim();
    if (name) document.cookie = `${name}=; expires=Thu, 01 Jan 1970 00:00:00 GMT; path=/`;
  }
}

type Sent = { url: string; method: string; headers: Headers; body: string };

/** A fetch that records requests; a refresh GET sets `_xsrf` as the server's Set-Cookie would. */
function fakeFetch(opts: { setsCookie?: boolean; fails?: boolean; delay?: boolean } = {}) {
  const { setsCookie = true, fails = false } = opts;
  const sent: Sent[] = [];
  let release: () => void = () => {};
  const gate = opts.delay ? new Promise<void>(r => (release = r)) : Promise.resolve();
  const fetch = vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
    const req = new Request(input, init);
    sent.push({
      url: req.url,
      method: req.method,
      headers: req.headers,
      body: req.method === 'GET' ? '' : await req.text(),
    });
    if (req.url.includes('_xsrf_refresh')) {
      await gate;
      if (fails) throw new TypeError('network down');
      if (setsCookie) document.cookie = '_xsrf=fresh-token; path=/';
      return new Response('<html></html>');
    }
    return new Response('{}');
  }) as unknown as typeof globalThis.fetch & { mock: unknown };
  return { fetch: fetch as typeof globalThis.fetch, sent, release, spy: fetch };
}

const write = (f: typeof globalThis.fetch, init: RequestInit = {}) =>
  f(`${BASE}api/contents/a.ipynb`, { method: 'PUT', body: '{"x":1}', ...init });
const refreshes = (sent: Sent[]) => sent.filter(s => s.url.includes('_xsrf_refresh'));

beforeEach(clearCookies);
afterEach(clearCookies);

describe('readCookie', () => {
  it('reads a cookie', () => {
    document.cookie = '_xsrf=first; path=/';
    expect(readCookie('_xsrf')).toBe('first');
    expect(readCookie('nope')).toBeUndefined();
  });

  it('takes the last match when the cookie is set twice', () => {
    vi.spyOn(document, 'cookie', 'get').mockReturnValue('_xsrf=old; a=b; _xsrf=new');
    // Same rule as JupyterLab's getCookie: tornado keeps the last duplicate.
    expect(readCookie('_xsrf')).toBe('new');
    expect(readCookie('xsrf')).toBeUndefined();
    vi.restoreAllMocks();
  });
});

describe('xsrfFetch (#1418)', () => {
  it('refreshes the cookie before a write that has none, and keeps the body', async () => {
    const { fetch, sent } = fakeFetch();
    await write(xsrfFetch(BASE, fetch));
    expect(sent).toHaveLength(2);
    const refresh = sent[0]!;
    expect(refresh.method).toBe('GET');
    expect(refresh.url).toMatch(/^http:\/\/localhost:3000\/\?_xsrf_refresh=\d+$/);
    expect(refresh.headers.get('Accept')).toBe('text/html');
    const put = sent[1]!;
    expect(put.method).toBe('PUT');
    expect(put.headers.get('X-XSRFToken')).toBe('fresh-token');
    expect(put.body).toBe('{"x":1}');
  });

  it('sets Content-Type to JSON on a write that has none, as an authenticated request would', async () => {
    const { fetch, sent } = fakeFetch();
    await xsrfFetch(BASE, fetch)(`${BASE}api/sessions/1`, { method: 'DELETE' });
    expect(sent[1]!.headers.get('X-XSRFToken')).toBe('fresh-token');
    expect(sent[1]!.headers.get('Content-Type')).toBe('application/json');
  });

  it('keeps an existing Content-Type', async () => {
    const { fetch, sent } = fakeFetch();
    await write(xsrfFetch(BASE, fetch), { headers: { 'Content-Type': 'text/plain' } });
    expect(sent[1]!.headers.get('Content-Type')).toBe('text/plain');
  });

  it('handles a lower-case method and a Request input', async () => {
    const { fetch, sent } = fakeFetch();
    const f = xsrfFetch(BASE, fetch);
    await f(new Request(`${BASE}api/x`, { method: 'post', body: 'b' }));
    expect(sent[1]!.method).toBe('POST');
    expect(sent[1]!.headers.get('X-XSRFToken')).toBe('fresh-token');
    expect(sent[1]!.body).toBe('b');
  });

  it('sends two writes at once with one refresh', async () => {
    const { fetch, sent, release } = fakeFetch({ delay: true });
    const f = xsrfFetch(BASE, fetch);
    const both = Promise.all([write(f), write(f, { method: 'DELETE', body: undefined })]);
    await vi.waitFor(() => expect(refreshes(sent)).toHaveLength(1));
    release();
    await both;
    expect(refreshes(sent)).toHaveLength(1);
    const writes = sent.filter(s => !s.url.includes('_xsrf_refresh'));
    expect(writes).toHaveLength(2);
    expect(writes.every(w => w.headers.get('X-XSRFToken') === 'fresh-token')).toBe(true);
  });

  it('rejects a write cancelled while the refresh runs, and sends nothing', async () => {
    const { fetch, sent, release } = fakeFetch({ delay: true });
    const f = xsrfFetch(BASE, fetch);
    const ctl = new AbortController();
    const done = write(f, { signal: ctl.signal });
    await vi.waitFor(() => expect(refreshes(sent)).toHaveLength(1));
    ctl.abort();
    await expect(done).rejects.toThrow();
    // The refresh never settled; nothing but it went out.
    expect(sent).toHaveLength(1);
    release();
  });

  it('sends the write unchanged when the refresh fails, without throwing', async () => {
    const { fetch, sent } = fakeFetch({ fails: true });
    await expect(write(xsrfFetch(BASE, fetch))).resolves.toBeInstanceOf(Response);
    expect(sent).toHaveLength(2);
    expect(sent[1]!.headers.has('X-XSRFToken')).toBe(false);
    expect(sent[1]!.body).toBe('{"x":1}');
  });

  it('sends the write unchanged when the page sets no cookie (npm run dev)', async () => {
    const { fetch, sent } = fakeFetch({ setsCookie: false });
    await write(xsrfFetch(BASE, fetch));
    expect(refreshes(sent)).toHaveLength(1);
    expect(sent[1]!.headers.has('X-XSRFToken')).toBe(false);
  });

  it('leaves a request that carries the header untouched, with no refresh', async () => {
    const { fetch, sent } = fakeFetch();
    await write(xsrfFetch(BASE, fetch), { headers: { 'X-XSRFToken': 'mine' } });
    expect(sent).toHaveLength(1);
    expect(sent[0]!.headers.get('X-XSRFToken')).toBe('mine');
  });

  it.each(['GET', 'HEAD', 'OPTIONS'])('passes %s through', async method => {
    const { fetch, sent } = fakeFetch();
    await xsrfFetch(BASE, fetch)(`${BASE}api/contents`, { method });
    expect(sent).toHaveLength(1);
    expect(sent[0]!.headers.has('X-XSRFToken')).toBe(false);
  });

  it('refreshes again when the cookie is gone later', async () => {
    const { fetch, sent } = fakeFetch();
    const f = xsrfFetch(BASE, fetch);
    await write(f);
    clearCookies();
    await write(f);
    expect(refreshes(sent)).toHaveLength(2);
  });

  it('forgets a refresh once it settles', async () => {
    const { fetch, sent } = fakeFetch({ fails: true });
    await refreshXsrf(BASE, fetch);
    await refreshXsrf(BASE, fetch);
    expect(refreshes(sent)).toHaveLength(2);
  });

  it('asks only the page’s own server base', async () => {
    const { fetch, sent } = fakeFetch();
    await write(xsrfFetch('http://localhost:3000/machines/m1/', fetch));
    expect(refreshes(sent)[0]!.url.startsWith('http://localhost:3000/machines/m1/?')).toBe(true);
  });
});
