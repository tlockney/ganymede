/**
 * Preserves binary `buffers` across `coincident`'s JSON-serialized worker RPC.
 *
 * `coincident` transfers RPC arguments via `JSON.stringify`/`JSON.parse`, which
 * turns `Uint8Array` into `{"0": ...}` and `ArrayBuffer` into `{}`. Tagging
 * binary entries with base64 lets widget `comm_open`, `comm_msg`, and
 * `comm_close` messages carry binary buffers cleanly in both directions when
 * cross-origin isolated (#292).
 */
export interface TaggedBase64Buffer {
  __ganymedeBase64: string;
}

export function isTaggedBase64Buffer(value: unknown): value is TaggedBase64Buffer {
  return (
    typeof value === 'object' &&
    value !== null &&
    '__ganymedeBase64' in value &&
    typeof (value as TaggedBase64Buffer).__ganymedeBase64 === 'string'
  );
}

function bytesToBase64(bytes: Uint8Array): string {
  let text = '';
  for (let i = 0; i < bytes.length; i += 0x8000) {
    text += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  }
  return btoa(text);
}

function base64ToBytes(text: string): Uint8Array {
  const raw = atob(text);
  const bytes = new Uint8Array(raw.length);
  for (let i = 0; i < raw.length; i++) bytes[i] = raw.charCodeAt(i);
  return bytes;
}

export function encodeCoincidentBuffers(buffers: unknown): unknown {
  if (!Array.isArray(buffers) || buffers.length === 0) return buffers;
  let changed = false;
  const out = buffers.map(buf => {
    const bytes = ArrayBuffer.isView(buf)
      ? new Uint8Array(buf.buffer, buf.byteOffset, buf.byteLength)
      : buf instanceof ArrayBuffer
        ? new Uint8Array(buf)
        : null;
    if (!bytes) return buf;
    changed = true;
    return { __ganymedeBase64: bytesToBase64(bytes) };
  });
  return changed ? out : buffers;
}

export function decodeCoincidentBuffers(buffers: unknown): unknown {
  if (!Array.isArray(buffers) || buffers.length === 0) return buffers;
  let changed = false;
  const out = buffers.map(buf => {
    if (!isTaggedBase64Buffer(buf)) return buf;
    changed = true;
    return base64ToBytes(buf.__ganymedeBase64);
  });
  return changed ? out : buffers;
}

export function encodeCoincidentMessage<T>(msg: T): T {
  if (!msg || typeof msg !== 'object') return msg;
  const buffers = (msg as { buffers?: unknown }).buffers;
  const encoded = encodeCoincidentBuffers(buffers);
  if (encoded === buffers) return msg;
  return { ...(msg as object), buffers: encoded } as T;
}

export function decodeCoincidentMessage<T>(msg: T): T {
  if (!msg || typeof msg !== 'object') return msg;
  const buffers = (msg as { buffers?: unknown }).buffers;
  const decoded = decodeCoincidentBuffers(buffers);
  if (decoded === buffers) return msg;
  return { ...(msg as object), buffers: decoded } as T;
}
