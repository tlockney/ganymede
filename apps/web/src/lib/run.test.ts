import { ServerConnection } from '@jupyterlab/services';
import { describe, expect, it, vi } from 'vitest';
import type { Backend } from './backends';
import { initialParams, newRunId, parseParams, runAvailable, runWithParams } from './run';

const settings = (fetch: typeof globalThis.fetch) =>
  ServerConnection.makeSettings({ baseUrl: 'http://h/', fetch });
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json' } });

describe('run with parameters', () => {
  it('takes a JSON object, and empty as {}', () => {
    expect(parseParams(' ')).toEqual({});
    expect(parseParams('{"day": "mon", "n": 2}')).toEqual({ day: 'mon', n: 2 });
    expect(() => parseParams('{day: mon}')).toThrow('aren’t JSON');
    expect(() => parseParams('[1]')).toThrow('must be a JSON object');
    expect(() => parseParams('null')).toThrow('must be a JSON object');
  });

  it('starts from the parameters `ganymede execute` recorded', () => {
    expect(initialParams(undefined)).toBe('{}');
    expect(initialParams({ host: {} })).toBe('{}');
    expect(initialParams({ params: [1] })).toBe('{}');
    expect(initialParams({ params: { day: 'mon' } })).toBe('{\n  "day": "mon"\n}');
  });

  it('posts the run and answers with its results', async () => {
    const fetch = vi.fn(async (_r: RequestInfo | URL, _i?: RequestInit) =>
      json({ path: 'r/Io.ipynb', status: 'ok', results: { total: 3 }, copy: 'runs/r/Io/x.ipynb' }),
    );
    const answer = await runWithParams(
      settings(fetch),
      'r/Io.ipynb',
      { day: 'mon' },
      { save: true },
    );
    const request = fetch.mock.calls[0]![0] as Request;
    expect(request.method).toBe('POST');
    expect(request.url).toMatch(/^http:\/\/h\/api\/notebooks\/run/);
    expect(await request.json()).toEqual({
      path: 'r/Io.ipynb',
      params: { day: 'mon' },
      save: 'copy',
      id: expect.stringMatching(/^[\w-]{1,64}$/),
    });
    expect(answer).toEqual({ status: 'ok', results: { total: 3 }, copy: 'runs/r/Io/x.ipynb' });

    fetch.mockResolvedValueOnce(json({ status: 'error', results: {}, error: 'NameError: x' }));
    const failed = await runWithParams(settings(fetch), 'Io.ipynb', {}, { save: false });
    expect(await (fetch.mock.calls[1]![0] as Request).json()).toEqual({
      path: 'Io.ipynb',
      params: {},
      id: expect.any(String),
    });
    expect(failed).toEqual({ status: 'error', results: {}, error: 'NameError: x' });
  });

  it('stops the run by its id when the request is aborted, and not after it ends', async () => {
    const fetch = vi.fn(async (r: RequestInfo | URL, _i?: RequestInit) => {
      const request = r as Request;
      if (request.method === 'DELETE') return new Response(null, { status: 204 });
      return new Promise<Response>((_resolve, reject) => {
        const aborted = () => reject(new DOMException('aborted', 'AbortError'));
        request.signal.addEventListener('abort', aborted);
      });
    });
    const controller = new AbortController();
    const signal = controller.signal;
    const running = runWithParams(settings(fetch), 'Io.ipynb', {}, { save: false, signal });
    await vi.waitFor(() => expect(fetch).toHaveBeenCalledTimes(1));
    const { id } = (await (fetch.mock.calls[0]![0] as Request).clone().json()) as { id: string };
    controller.abort();
    await expect(running).rejects.toThrow();
    await vi.waitFor(() => expect(fetch).toHaveBeenCalledTimes(2));
    const stop = fetch.mock.calls[1]![0] as Request;
    expect(stop.method).toBe('DELETE');
    // ServerConnection adds a cache-busting query to the URL.
    expect(new URL(stop.url).pathname).toBe(`/api/notebooks/run/${id}`);

    // A run that has answered has nothing to stop.
    fetch.mockResolvedValueOnce(json({ status: 'ok', results: {} }));
    const later = new AbortController();
    await runWithParams(settings(fetch), 'Io.ipynb', {}, { save: false, signal: later.signal });
    later.abort();
    expect(fetch).toHaveBeenCalledTimes(3);
  });

  it('names each run apart, also without randomUUID', () => {
    expect(newRunId()).not.toBe(newRunId());
    const uuid = vi.spyOn(globalThis.crypto, 'randomUUID');
    uuid.mockReturnValue(undefined as never);
    try {
      expect(newRunId()).toMatch(/^[0-9a-f]{32}$/);
    } finally {
      vi.restoreAllMocks();
    }
  });

  it('says what went wrong before the run, and when the server has no run', async () => {
    const fetch = vi.fn(async () =>
      json({ message: 'no kernelspec named python3', reason: null }, 400),
    );
    await expect(runWithParams(settings(fetch), 'Io.ipynb', {}, { save: false })).rejects.toThrow(
      'no kernelspec named python3',
    );
    // jupyter_server: no such route.
    fetch.mockResolvedValueOnce(json({ message: 'Not Found' }, 404));
    await expect(runWithParams(settings(fetch), 'Io.ipynb', {}, { save: false })).rejects.toThrow(
      'It needs Ganymede',
    );
    fetch.mockResolvedValueOnce(new Response('<html>', { status: 404 }));
    await expect(runWithParams(settings(fetch), 'Io.ipynb', {}, { save: false })).rejects.toThrow(
      'It needs Ganymede',
    );
    fetch.mockResolvedValueOnce(json({ unexpected: true }));
    await expect(runWithParams(settings(fetch), 'Io.ipynb', {}, { save: false })).rejects.toThrow(
      'It needs Ganymede',
    );
    // Ganymede 0.8 and 0.9 run, but keep no copies.
    fetch.mockResolvedValueOnce(
      json({ message: 'save must be false; this server keeps no copies of runs yet' }, 400),
    );
    await expect(runWithParams(settings(fetch), 'Io.ipynb', {}, { save: true })).rejects.toThrow(
      'Saving the executed notebook needs Ganymede 0.10 or later.',
    );
  });
});

describe('runAvailable', () => {
  const backend = (config: Backend['config']) => ({ config }) as Backend;

  it('is a Ganymede server that runs the kernels', () => {
    expect(runAvailable(backend({ kind: 'ganymede', url: '', token: '' }))).toBe(true);
    expect(runAvailable(undefined)).toBe(false);
    expect(runAvailable(backend({ kind: 'browser' }))).toBe(false);
    expect(runAvailable(backend({ kind: 'ganymede', url: '', token: '', kernels: 'page' }))).toBe(
      false,
    );
    expect(runAvailable(backend({ kind: 'ganymede', url: '', token: '', kernels: 'both' }))).toBe(
      false,
    );
  });
});
