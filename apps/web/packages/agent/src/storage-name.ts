// The app imports this module up front, to delete a database, so it holds no
// Pi runtime code.

/** Deterministic, short IndexedDB database name for one notebook's agent session. */
export function agentStorageName(storageKey: string): string {
  // Two independent 32-bit FNV-1a passes -> 16-char hex digest.
  let h1 = 0x811c9dc5;
  let h2 = 0x01000193;
  for (let i = 0; i < storageKey.length; i++) {
    const ch = storageKey.charCodeAt(i);
    h1 = Math.imul(h1 ^ ch, 0x01000193) >>> 0;
    h2 = Math.imul(h2 ^ (ch + i), 0x85ebca6b) >>> 0;
  }
  return `ganymede-agent:${h1.toString(16).padStart(8, '0')}${h2.toString(16).padStart(8, '0')}`;
}
