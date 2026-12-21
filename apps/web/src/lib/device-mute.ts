/**
 * The page's muted hosts (#1222): servers whose kernels' `device` calls the
 * person turned away for this session, from a click-through prompt or a
 * `ui.*` dialog of the browser fallback. In memory only, so reloading the
 * page clears it. In the app, the Swift bridge keeps its own list (shared
 * by every window, unmuted from the toolbar or Settings › Device), and
 * this one stays empty.
 */

/** A server a notebook's kernels run on, as a mute names it. */
export interface DeviceHost {
  /** What keys the mute: the server's base URL. */
  key: string;
  /** What the prompt calls it, such as "mini.local:8888". */
  name: string;
}

/** The error message a muted host's calls get. */
export function mutedMessage(host: DeviceHost): string {
  return `${host.name} is muted for this session: this page turns its kernels' device calls away (reload the page to unmute)`;
}

export class DeviceMutes {
  private readonly hosts = new Map<string, DeviceHost>();
  private readonly listeners = new Set<(host: DeviceHost, muted: boolean) => void>();

  isMuted(key: string): boolean {
    return this.hosts.has(key);
  }

  /** The muted hosts, in the order they were muted. */
  get muted(): DeviceHost[] {
    return [...this.hosts.values()];
  }

  /** Mutes `host`: every listener hears of it once, however often it is muted. */
  mute(host: DeviceHost): void {
    if (this.hosts.has(host.key)) return;
    this.hosts.set(host.key, host);
    for (const listener of [...this.listeners]) listener(host, true);
  }

  unmute(key: string): void {
    const host = this.hosts.get(key);
    if (!host) return;
    this.hosts.delete(key);
    for (const listener of [...this.listeners]) listener(host, false);
  }

  /** Calls `listener` on each mute and unmute; returns a function that stops it. */
  subscribe(listener: (host: DeviceHost, muted: boolean) => void): () => void {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  }
}

/** The page's one list: every notebook of a host is muted together. */
export const deviceMutes = new DeviceMutes();

/**
 * The host a notebook's kernels run on: its server's base URL, resolved
 * against the page, named by its host and port. A base URL that doesn't
 * parse keys and names itself.
 */
export function deviceHost(baseUrl: string, page: string = globalThis.location?.href): DeviceHost {
  try {
    const url = new URL(baseUrl, page);
    return { key: url.href, name: url.host || url.href };
  } catch {
    return { key: baseUrl, name: baseUrl };
  }
}
