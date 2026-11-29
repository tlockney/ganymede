/**
 * Reads a data file's bytes for the data view (#671, #678).
 *
 * Whole-file reads (`whole = true`, e.g. JSON, Parquet, DuckDB registration)
 * ask the size first via the contents API and refuse files past their cap
 * before fetching.
 *
 * Partial previews (`whole = false`, e.g. CSV and TSV) against a Ganymede
 * server request `Range: bytes=0-<limit>` (`limit + 1` bytes) from
 * `files/<path>`, so servers that stream ranges (Ganymede 0.13.0+,
 * ganymede#875) send only the preview window without loading the whole file
 * into memory, even past `MAX_FILE_BYTES`. If a server ignores `Range` and
 * answers `200 OK`, `Content-Length` is checked against `ceiling` and the
 * stream is still capped and aborted at `limit`. Known 0-byte files omit
 * `Range`, and a `416` with `Content-Range: bytes *\/0` is treated as empty.
 * The in-browser backend has only the contents API, which hands over the
 * whole file, so it refuses files past `ceiling` before fetching and slices
 * after the fact.
 */
import { URLExt } from '@jupyterlab/coreutils';
import { ServerConnection } from '@jupyterlab/services';
import type { Backend } from './backends';
import { MAX_FILE_BYTES } from './data-files';

export interface Bytes {
  bytes: Uint8Array;
  /** The file has more bytes than were read. */
  truncated: boolean;
}

export type ContentRange =
  | { kind: 'range'; start: number; end: number; total?: number }
  | { kind: 'unsatisfied'; total: number };

/** Thrown when a file is over what the data view will fetch or hold. */
export class TooLarge extends Error {
  constructor(
    readonly size: number,
    readonly limit: number,
  ) {
    super(`This file is ${megabytes(size)}, over the ${megabytes(limit)} the data view opens.`);
  }
}

export function megabytes(n: number): string {
  return `${(n / (1024 * 1024)).toFixed(n < 10 * 1024 * 1024 ? 1 : 0)} MB`;
}

/**
 * Parses an RFC 9110 `Content-Range` header for the `bytes` unit:
 * `bytes <start>-<end>/<total|*>`, or `bytes *\/<total>` (for `416`).
 * Returns `null` when missing, another unit, or malformed.
 */
export function parseContentRange(value: string | null): ContentRange | null {
  if (!value) return null;
  const trimmed = value.trim();
  const unsatisfied = /^bytes\s+\*\/(\d+)$/i.exec(trimmed);
  if (unsatisfied) {
    const total = Number(unsatisfied[1]);
    return Number.isSafeInteger(total) ? { kind: 'unsatisfied', total } : null;
  }
  const range = /^bytes\s+(\d+)-(\d+)\/(\d+|\*)$/i.exec(trimmed);
  if (!range) return null;
  const start = Number(range[1]);
  const end = Number(range[2]);
  if (!Number.isSafeInteger(start) || !Number.isSafeInteger(end) || start > end) return null;
  if (range[3] === '*') return { kind: 'range', start, end };
  const total = Number(range[3]);
  if (!Number.isSafeInteger(total) || end >= total) return null;
  return { kind: 'range', start, end, total };
}

function contentLength(headers: Headers): number | undefined {
  const raw = headers.get('content-length')?.trim();
  if (!raw || !/^\d+$/.test(raw)) return undefined;
  const n = Number(raw);
  return Number.isFinite(n) ? n : undefined;
}

function linkSignal(
  caller: AbortSignal | null | undefined,
  controller: AbortController,
): () => void {
  if (!caller) return () => {};
  if (caller.aborted) {
    controller.abort(caller.reason);
    return () => {};
  }
  const onAbort = () => controller.abort(caller.reason);
  caller.addEventListener('abort', onAbort, { once: true });
  return () => caller.removeEventListener('abort', onAbort);
}

function requestInit(
  settings: ServerConnection.ISettings,
  rangeLimit: number | undefined,
  signal: AbortSignal,
): RequestInit {
  if (rangeLimit === undefined) return { signal };
  const range = `bytes=0-${Math.max(0, Math.floor(rangeLimit))}`;
  if (settings.init?.headers) {
    const headers = new Headers(settings.init.headers);
    headers.set('Range', range);
    return { headers, signal };
  }
  return { headers: { Range: range }, signal };
}

/** What a model from the contents API holds, as bytes: text, JSON or base64, as stored. */
export function modelBytes(model: { content?: unknown; format?: string | null }): Uint8Array {
  const { content, format } = model;
  if (format === 'base64' && typeof content === 'string') {
    return Uint8Array.from(atob(content), c => c.charCodeAt(0));
  }
  if (typeof content === 'string') return new TextEncoder().encode(content);
  return new TextEncoder().encode(content === undefined ? '' : JSON.stringify(content));
}

/**
 * The first `limit` bytes of the file. With `whole`, a file past `ceiling`
 * (`min(limit, MAX_FILE_BYTES)` by default) is refused (`TooLarge`) rather
 * than cut, for formats that can't be. Without `whole`, a Ganymede server is
 * asked for `Range: bytes=0-<limit>` (`limit + 1` bytes) so files past
 * `ceiling` preview cleanly when the server answers `206`; if it falls back
 * to `200`, `ceiling` and the stream cap still guard memory.
 */
export async function readBytes(
  backend: Backend,
  path: string,
  limit: number,
  whole = false,
  ceiling = whole ? Math.min(limit, MAX_FILE_BYTES) : MAX_FILE_BYTES,
): Promise<Bytes> {
  const { contents } = backend.services;
  const size = (await contents.get(path, { content: false })).size;
  const wholeCap = Math.min(limit, ceiling);
  if (backend.config.kind === 'ganymede') {
    if (whole && typeof size === 'number' && size > wholeCap) throw new TooLarge(size, wholeCap);
    // Use contents.serverSettings when available: in `kernels: 'page'` mode,
    // `services.serverSettings` points at the in-page server while
    // `contents.serverSettings` points at the real Ganymede server.
    const settings = contents.serverSettings ?? backend.services.serverSettings;
    const url = URLExt.join(settings.baseUrl, 'files', URLExt.encodeParts(path));
    // Ask for `limit + 1` bytes (inclusive `0..limit`) so a 206 without
    // `Content-Range` still tells us whether more bytes follow. Omit `Range`
    // when the contents model already reports a 0-byte file to avoid a 416.
    const sendRange = !whole && size !== 0;
    const controller = new AbortController();
    const unlink = linkSignal(settings.init?.signal, controller);
    try {
      const res = await ServerConnection.makeRequest(
        url,
        requestInit(settings, sendRange ? limit : undefined, controller.signal),
        settings,
      );
      if (sendRange && res.status === 416) {
        const range = parseContentRange(res.headers.get('content-range'));
        if (range?.kind === 'unsatisfied' && range.total === 0) {
          await res.body?.cancel();
          return { bytes: new Uint8Array(0), truncated: false };
        }
      }
      if (!res.ok) throw new Error(await failure(res));
      if (res.status === 206) {
        const rawRange = res.headers.get('content-range');
        const range = parseContentRange(rawRange);
        if (rawRange !== null && (range?.kind !== 'range' || range.start !== 0)) {
          await res.body?.cancel();
          controller.abort();
          throw new Error('The server returned an unexpected byte range.');
        }
        if (
          whole &&
          range?.kind === 'range' &&
          range.total !== undefined &&
          range.total > wholeCap
        ) {
          await res.body?.cancel();
          controller.abort();
          throw new TooLarge(range.total, wholeCap);
        }
        let stream: Bytes;
        try {
          stream = await readStream(res, limit, whole, ceiling);
        } catch (e) {
          controller.abort();
          throw e;
        }
        if (stream.truncated) controller.abort();
        if (
          whole &&
          (range?.kind !== 'range' ||
            range.total === undefined ||
            range.total > stream.bytes.length)
        ) {
          throw new Error('The server returned only part of the file.');
        }
        const truncated =
          stream.truncated ||
          (range?.kind === 'range' &&
            range.total !== undefined &&
            range.total > stream.bytes.length);
        return { bytes: stream.bytes, truncated };
      }
      if (!res.body && typeof size === 'number' && size > (whole ? wholeCap : ceiling)) {
        controller.abort();
        throw new TooLarge(size, whole ? wholeCap : ceiling);
      }
      try {
        const stream = await readStream(res, limit, whole, ceiling);
        if (stream.truncated) controller.abort();
        return stream;
      } catch (e) {
        controller.abort();
        throw e;
      }
    } finally {
      unlink();
    }
  }
  const browserCap = whole ? wholeCap : ceiling;
  if (typeof size === 'number' && size > browserCap) throw new TooLarge(size, browserCap);
  // As stored: asking JupyterLite for base64 runs btoa over text, which
  // garbles accents and throws past U+00FF.
  const all = modelBytes(await contents.get(path, { content: true }));
  const cap = whole ? wholeCap : limit;
  if (all.length > cap) {
    if (whole) throw new TooLarge(all.length, cap);
    return { bytes: all.slice(0, limit), truncated: true };
  }
  return { bytes: all, truncated: false };
}

async function failure(res: Response): Promise<string> {
  try {
    const body = (await res.json()) as { message?: string };
    if (body.message) return body.message;
  } catch {
    // Not JSON: keep the status.
  }
  return res.status === 404 ? 'The file no longer exists.' : `The server answered ${res.status}.`;
}

/** Reads a response's body up to `limit` bytes, then stops the transfer. */
export async function readStream(
  res: Response,
  limit: number,
  whole: boolean,
  ceiling = whole ? Math.min(limit, MAX_FILE_BYTES) : MAX_FILE_BYTES,
): Promise<Bytes> {
  const cap = whole ? Math.min(limit, ceiling) : limit;
  const declared = contentLength(res.headers);
  if (declared !== undefined) {
    if (whole && declared > cap) {
      await res.body?.cancel();
      throw new TooLarge(declared, cap);
    }
    if (!whole && (res.status !== 206 || !res.body) && declared > ceiling) {
      await res.body?.cancel();
      throw new TooLarge(declared, ceiling);
    }
  }
  if (!res.body) {
    const all = new Uint8Array(await res.arrayBuffer());
    if (all.length > cap) {
      if (whole) throw new TooLarge(all.length, cap);
      return { bytes: all.slice(0, limit), truncated: true };
    }
    return { bytes: all, truncated: false };
  }
  const reader = res.body.getReader();
  const chunks: Uint8Array[] = [];
  let size = 0;
  let truncated = false;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    chunks.push(value);
    size += value.length;
    if (size > cap) {
      if (whole) {
        await reader.cancel();
        throw new TooLarge(size, cap);
      }
      truncated = true;
      await reader.cancel();
      break;
    }
  }
  const out = new Uint8Array(Math.min(size, limit));
  let at = 0;
  for (const c of chunks) {
    const take = Math.min(c.length, out.length - at);
    out.set(c.subarray(0, take), at);
    at += take;
    if (at >= out.length) break;
  }
  return { bytes: out, truncated };
}

/**
 * Text from bytes: UTF-8 (a BOM is dropped), or UTF-16 when a byte order
 * mark says so. Other encodings (Latin-1, Windows-1252) read as UTF-8, and
 * show U+FFFD where it doesn't fit.
 */
export function decodeText(bytes: Uint8Array): string {
  const [a, b] = bytes;
  const label =
    a === 0xff && b === 0xfe ? 'utf-16le' : a === 0xfe && b === 0xff ? 'utf-16be' : 'utf-8';
  return new TextDecoder(label).decode(bytes);
}
