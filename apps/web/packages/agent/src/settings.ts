// The agent's settings and API keys (ganymede-ui#165).
//
// The app imports this module up front, so it holds no Pi runtime code:
// only types from pi-ai, which the build erases. `models.ts`, which the app
// loads only once the agent is on, turns these settings into Pi's models.

import type { Credential, CredentialInfo, CredentialStore } from '@earendil-works/pi-ai';
import type { ApprovalMode } from './types';

export type { ApprovalMode } from './types';

export interface ApprovalModeInfo {
  id: ApprovalMode;
  name: string;
  shortName: string;
  description: string;
}

export const APPROVAL_MODES: readonly ApprovalModeInfo[] = [
  {
    id: 'ask',
    name: 'Ask every time',
    shortName: 'Ask',
    description:
      'Prompt before every notebook edit, kernel or cell run, workspace file write, and shell command.',
  },
  {
    id: 'notebook',
    name: 'Auto-run notebook',
    shortName: 'Auto: Notebook',
    description:
      'Auto-apply notebook edits and run cells/kernel code up to the safety-valve limit; still ask for workspace file writes and shell commands.',
  },
  {
    id: 'full',
    name: 'Full auto (guarded)',
    shortName: 'Full auto',
    description:
      'Also allow workspace file writes and non-destructive shell commands; pauses on best-effort destructive shell checks, untrusted notebooks, repeated failures, or the auto-run limit.',
  },
];

export const DEFAULT_APPROVAL_MODE: ApprovalMode = 'ask';
export const DEFAULT_MAX_AUTO_RUNS = 8;
export const MIN_MAX_AUTO_RUNS = 1;
export const MAX_MAX_AUTO_RUNS = 50;

export function isApprovalMode(value: unknown): value is ApprovalMode {
  return APPROVAL_MODES.some(m => m.id === value);
}

export function approvalModeInfo(mode: ApprovalMode): ApprovalModeInfo {
  return APPROVAL_MODES.find(m => m.id === mode) ?? APPROVAL_MODES[0]!;
}

export function clampMaxAutoRuns(value: unknown): number {
  if (typeof value !== 'number' || !Number.isFinite(value)) return DEFAULT_MAX_AUTO_RUNS;
  return Math.min(MAX_MAX_AUTO_RUNS, Math.max(MIN_MAX_AUTO_RUNS, Math.round(value)));
}

/**
 * Where the agent's model runs. `openai-compatible` is an external
 * OpenAI-compatible API (OpenRouter, Ollama Cloud); `local` is a local
 * OpenAI-compatible server (Ollama, LM Studio).
 */
export type ProviderId = 'anthropic' | 'openai' | 'google' | 'openai-compatible' | 'local';

export interface ProviderInfo {
  id: ProviderId;
  name: string;
  /** The model picked when the person picks this provider (empty when the server decides). */
  defaultModel: string;
  /** Whether a request needs a key. A local server usually takes none. */
  needsKey: boolean;
  /** Whether this provider takes a custom server URL (`baseUrl`). */
  needsBaseUrl: boolean;
  /** The server URL filled in when picking this provider. */
  defaultBaseUrl: string;
}

/** Ollama's OpenAI-compatible endpoint; LM Studio's is http://localhost:1234/v1. */
export const DEFAULT_LOCAL_URL = 'http://localhost:11434/v1';

export const PROVIDERS: readonly ProviderInfo[] = [
  {
    id: 'anthropic',
    name: 'Anthropic',
    defaultModel: 'claude-sonnet-5-5',
    needsKey: true,
    needsBaseUrl: false,
    defaultBaseUrl: '',
  },
  {
    id: 'openai',
    name: 'OpenAI',
    defaultModel: 'gpt-5.5',
    needsKey: true,
    needsBaseUrl: false,
    defaultBaseUrl: '',
  },
  {
    id: 'google',
    name: 'Google',
    defaultModel: 'gemini-3.5-flash',
    needsKey: true,
    needsBaseUrl: false,
    defaultBaseUrl: '',
  },
  {
    id: 'openai-compatible',
    name: 'OpenAI-compatible server',
    defaultModel: '',
    needsKey: true,
    needsBaseUrl: true,
    defaultBaseUrl: '',
  },
  {
    id: 'local',
    name: 'Local server',
    defaultModel: 'llama3.1',
    needsKey: false,
    needsBaseUrl: true,
    defaultBaseUrl: DEFAULT_LOCAL_URL,
  },
];

export function providerInfo(id: ProviderId): ProviderInfo {
  return PROVIDERS.find(p => p.id === id) ?? PROVIDERS[0]!;
}

export interface AgentSettings {
  /** Off by default: nothing of the agent loads until it is on. */
  enabled: boolean;
  provider: ProviderId;
  model: string;
  /** The server's base URL. Used with providers where `needsBaseUrl` is true. */
  baseUrl: string;
  /** Default approval mode for new agent sessions (#1121). */
  approvalMode: ApprovalMode;
  /** Safety-valve limit: max consecutive auto-approved executions per user request (#1121). */
  maxAutoRuns: number;
}

export const DEFAULT_SETTINGS: AgentSettings = {
  enabled: false,
  provider: 'anthropic',
  model: providerInfo('anthropic').defaultModel,
  baseUrl: DEFAULT_LOCAL_URL,
  approvalMode: DEFAULT_APPROVAL_MODE,
  maxAutoRuns: DEFAULT_MAX_AUTO_RUNS,
};

const SETTINGS_KEY = 'ganymede-ui:agent';
const KEY_PREFIX = 'ganymede-ui:agent-key:';

/**
 * The page's storage of that kind, or `null` where reading it throws
 * (blocked storage, some private modes) or the global is missing.
 * Callers pass `null` for "no storage": `undefined` would take the default
 * parameter and read the real globals, which Node 25 and later may also have.
 */
function storage(kind: 'localStorage' | 'sessionStorage'): Storage | null {
  try {
    return globalThis[kind] ?? null;
  } catch {
    return null;
  }
}

function isProvider(value: unknown): value is ProviderId {
  return PROVIDERS.some(p => p.id === value);
}

/** The saved settings, with defaults for anything missing or malformed. */
export function loadAgentSettings(store: Storage | null = storage('localStorage')): AgentSettings {
  let raw: Record<string, unknown> = {};
  try {
    const parsed: unknown = JSON.parse(store?.getItem(SETTINGS_KEY) ?? '{}');
    if (parsed && typeof parsed === 'object') raw = parsed as Record<string, unknown>;
  } catch {
    // Unreadable settings: start from the defaults.
  }
  const provider = isProvider(raw.provider) ? raw.provider : DEFAULT_SETTINGS.provider;
  const info = providerInfo(provider);
  return {
    enabled: raw.enabled === true,
    provider,
    model: typeof raw.model === 'string' && raw.model ? raw.model : info.defaultModel,
    baseUrl:
      typeof raw.baseUrl === 'string' && raw.baseUrl
        ? raw.baseUrl
        : info.needsBaseUrl
          ? info.defaultBaseUrl
          : DEFAULT_LOCAL_URL,
    approvalMode: isApprovalMode(raw.approvalMode) ? raw.approvalMode : DEFAULT_APPROVAL_MODE,
    maxAutoRuns: clampMaxAutoRuns(raw.maxAutoRuns),
  };
}

const listeners = new Set<() => void>();
let listeningToStorage = false;

function onStorageEvent(event: StorageEvent): void {
  if (event.key !== SETTINGS_KEY && event.key !== null) return;
  for (const listener of [...listeners]) listener();
}

function attachStorageListener(): void {
  if (listeningToStorage) return;
  if (typeof window === 'undefined' || typeof window.addEventListener !== 'function') return;
  window.addEventListener('storage', onStorageEvent);
  listeningToStorage = true;
}

function detachStorageListener(): void {
  if (!listeningToStorage) return;
  if (typeof window !== 'undefined' && typeof window.removeEventListener === 'function') {
    window.removeEventListener('storage', onStorageEvent);
  }
  listeningToStorage = false;
}

/** Saves the settings. They hold no secrets, so they go in `localStorage`. */
export function saveAgentSettings(
  settings: AgentSettings,
  store: Storage | null = storage('localStorage'),
): void {
  try {
    store?.setItem(SETTINGS_KEY, JSON.stringify(settings));
  } catch {
    // Storage full or blocked: the settings last as long as the page.
  }
  for (const listener of [...listeners]) listener();
}

/** Calls `listener` after each save or cross-tab storage update, until the returned function is called. */
export function onAgentSettingsChange(listener: () => void): () => void {
  listeners.add(listener);
  attachStorageListener();
  return () => {
    listeners.delete(listener);
    if (listeners.size === 0) detachStorageListener();
  };
}

/**
 * Where the Settings sheet and the agent keep API keys: pi-ai's
 * `CredentialStore`, plus what the sheet needs.
 */
export interface KeyStore extends CredentialStore {
  /** Keys always outlive the page (the apps' Keychain), so the sheet offers no "Remember". */
  readonly persistent: boolean;
  /** Whether the provider's key outlives the page. */
  remembered(providerId: string): boolean;
  /** Sets the provider's key; an empty key removes it. `remember` matters only when not `persistent`. */
  setKey(providerId: string, key: string, remember: boolean): Promise<void>;
}

/**
 * API keys, one per provider, as pi-ai's `CredentialStore`, so Pi's models
 * read them when they make a request.
 *
 * A key lives in `sessionStorage` (this tab, until it closes) unless the
 * person asks to remember it, which puts it in `localStorage`. Never in
 * IndexedDB: kernels in this page run in Workers on the same origin, and a
 * Worker can open IndexedDB but has no Web Storage. The Apple apps use
 * `KeychainCredentialStore` instead.
 */
export class BrowserCredentialStore implements KeyStore {
  readonly persistent = false;
  private chains = new Map<string, Promise<unknown>>();

  constructor(
    private session: Storage | null = storage('sessionStorage'),
    private local: Storage | null = storage('localStorage'),
  ) {}

  private get(store: Storage | null, providerId: string): Credential | undefined {
    try {
      const raw = store?.getItem(KEY_PREFIX + providerId);
      if (!raw) return undefined;
      const parsed = JSON.parse(raw) as Credential;
      return parsed && parsed.type === 'api_key' ? parsed : undefined;
    } catch {
      return undefined;
    }
  }

  /** Throws when the storage is missing or refuses the write, so a key is never lost silently. */
  private put(store: Storage | null, providerId: string, credential: Credential): void {
    if (!store) throw new Error('this browser blocks storage for this page');
    store.setItem(KEY_PREFIX + providerId, JSON.stringify(credential));
  }

  private remove(store: Storage | null, providerId: string): void {
    try {
      store?.removeItem(KEY_PREFIX + providerId);
    } catch {
      // Blocked storage holds nothing to remove.
    }
  }

  /** Runs writes for one provider one at a time, as `CredentialStore` asks. */
  private serial<T>(providerId: string, task: () => Promise<T>): Promise<T> {
    const previous = this.chains.get(providerId) ?? Promise.resolve();
    const next = previous.catch(() => {}).then(task);
    this.chains.set(
      providerId,
      next.catch(() => {}),
    );
    return next;
  }

  /** Whether the provider's key is kept in `localStorage`. */
  remembered(providerId: string): boolean {
    return this.get(this.local, providerId) !== undefined;
  }

  async read(providerId: string): Promise<Credential | undefined> {
    return this.get(this.local, providerId) ?? this.get(this.session, providerId);
  }

  async list(): Promise<readonly CredentialInfo[]> {
    const ids = new Set<string>();
    for (const store of [this.local, this.session]) {
      try {
        for (let i = 0; store && i < store.length; i++) {
          const key = store.key(i);
          if (key?.startsWith(KEY_PREFIX)) ids.add(key.slice(KEY_PREFIX.length));
        }
      } catch {
        // Blocked storage lists nothing.
      }
    }
    return [...ids].map(providerId => ({ providerId, type: 'api_key' as const }));
  }

  /** Writes back to wherever the key is now: `localStorage` if remembered, else `sessionStorage`. */
  modify(
    providerId: string,
    fn: (current: Credential | undefined) => Promise<Credential | undefined>,
  ): Promise<Credential | undefined> {
    return this.serial(providerId, async () => {
      const current = await this.read(providerId);
      const next = await fn(current);
      if (next === undefined) return current;
      this.put(this.remembered(providerId) ? this.local : this.session, providerId, next);
      return next;
    });
  }

  delete(providerId: string): Promise<void> {
    return this.serial(providerId, async () => {
      this.remove(this.local, providerId);
      this.remove(this.session, providerId);
    });
  }

  /**
   * Sets the provider's key from the Settings sheet; an empty key removes it.
   * `remember` picks `localStorage` over `sessionStorage`. The new key is
   * written first and only then taken out of the other storage, so a failed
   * write keeps the old key and rejects.
   */
  setKey(providerId: string, key: string, remember: boolean): Promise<void> {
    return this.serial(providerId, async () => {
      if (!key) {
        this.remove(this.local, providerId);
        this.remove(this.session, providerId);
        return;
      }
      const [target, other] = remember ? [this.local, this.session] : [this.session, this.local];
      this.put(target, providerId, { type: 'api_key', key });
      this.remove(other, providerId);
    });
  }
}

/** A store holding one key, unsaved: for the Settings sheet's Test button. */
export function keyOnly(providerId: string, key: string): CredentialStore {
  const credential: Credential | undefined = key ? { type: 'api_key', key } : undefined;
  return {
    read: async id => (id === providerId ? credential : undefined),
    list: async () => (credential ? [{ providerId, type: 'api_key' as const }] : []),
    modify: async (id, fn) =>
      id === providerId ? ((await fn(credential)) ?? credential) : fn(undefined),
    delete: async () => {},
  };
}

/** The Apple apps' `agentKeys` script message handler, which answers each message. */
export interface AgentKeysHandler {
  postMessage(
    body: { op: 'get'; provider: string } | { op: 'set'; provider: string; key: string },
  ): Promise<unknown>;
}

/**
 * API keys in the Apple apps' Keychain, through the app's `agentKeys`
 * handler (ganymede-ui#166). The app answers only the page it loaded, not
 * output frames, and the kernels' web view has no such handler.
 */
export class KeychainCredentialStore implements KeyStore {
  readonly persistent = true;
  private chains = new Map<string, Promise<unknown>>();

  constructor(private handler: AgentKeysHandler) {}

  private async get(providerId: string): Promise<Credential | undefined> {
    const key = await this.handler.postMessage({ op: 'get', provider: providerId });
    return typeof key === 'string' && key ? { type: 'api_key', key } : undefined;
  }

  /** Rejects with the app's error when the Keychain refuses, so a key is never lost silently. */
  private async put(providerId: string, key: string): Promise<void> {
    await this.handler.postMessage({ op: 'set', provider: providerId, key });
  }

  private serial<T>(providerId: string, task: () => Promise<T>): Promise<T> {
    const previous = this.chains.get(providerId) ?? Promise.resolve();
    const next = previous.catch(() => {}).then(task);
    this.chains.set(
      providerId,
      next.catch(() => {}),
    );
    return next;
  }

  remembered(_providerId: string): boolean {
    return true;
  }

  read(providerId: string): Promise<Credential | undefined> {
    return this.get(providerId);
  }

  /** The app stores keys only for the known providers, so asks about each. */
  async list(): Promise<readonly CredentialInfo[]> {
    const found: CredentialInfo[] = [];
    for (const { id } of PROVIDERS) {
      if (await this.get(id).catch(() => undefined))
        found.push({ providerId: id, type: 'api_key' });
    }
    return found;
  }

  modify(
    providerId: string,
    fn: (current: Credential | undefined) => Promise<Credential | undefined>,
  ): Promise<Credential | undefined> {
    return this.serial(providerId, async () => {
      const current = await this.get(providerId);
      const next = await fn(current);
      if (next === undefined) return current;
      if (next.type !== 'api_key' || !next.key) {
        throw new Error('the Keychain store holds only API keys');
      }
      await this.put(providerId, next.key);
      return next;
    });
  }

  delete(providerId: string): Promise<void> {
    return this.serial(providerId, () => this.put(providerId, ''));
  }

  /** `remember` is ignored: the Keychain always keeps the key. */
  setKey(providerId: string, key: string, _remember: boolean): Promise<void> {
    return this.serial(providerId, () => this.put(providerId, key));
  }
}

/** The app's `agentKeys` handler, when this page runs in the Apple apps. */
function agentKeysHandler(): AgentKeysHandler | undefined {
  try {
    const webkit = (globalThis as { webkit?: { messageHandlers?: Record<string, unknown> } })
      .webkit;
    const handler = webkit?.messageHandlers?.agentKeys as AgentKeysHandler | undefined;
    return typeof handler?.postMessage === 'function' ? handler : undefined;
  } catch {
    return undefined;
  }
}

/**
 * Moves keys an older build left in web storage into the Keychain
 * (ganymede-ui#849): a connected machine's window had no `agentKeys`
 * handler, so its keys went to `BrowserCredentialStore`. Each one goes to
 * the Keychain when that has none for the provider, and leaves web storage
 * either way, so no key stays readable there. One the Keychain refuses
 * stays where it was.
 */
export async function adoptBrowserKeys(
  keychain: KeyStore,
  browser: KeyStore = new BrowserCredentialStore(),
): Promise<void> {
  for (const { providerId } of await browser.list()) {
    try {
      const old = await browser.read(providerId);
      if (old?.type === 'api_key' && old.key && !(await keychain.read(providerId))) {
        await keychain.setKey(providerId, old.key, true);
      }
      await browser.delete(providerId);
    } catch {
      // Kept in web storage; the next page load tries again.
    }
  }
}

/** The page's key store, shared by the Settings sheet and the agent: the Keychain in the apps. */
export function pageKeyStore(
  handler = agentKeysHandler(),
  browser: KeyStore = new BrowserCredentialStore(),
): KeyStore {
  if (!handler) return browser;
  const keychain = new KeychainCredentialStore(handler);
  void adoptBrowserKeys(keychain, browser);
  return keychain;
}

export const credentials: KeyStore = pageKeyStore();

/**
 * Asks the app to show its Settings sheet. The Mac app's Agent Settings
 * menu item sends it (ganymede-ui#166).
 */
export const SHOW_SETTINGS_EVENT = 'ganymede:show-settings';

/**
 * Cell metadata key marking cells inserted or edited by the built-in agent
 * (#123, #249). Distinct from `metadata.ganymede.agent` (used by MCP journals)
 * so editing a regular notebook with the built-in agent does not switch its
 * default view to Journal.
 */
export const AGENT_CELL_METADATA_KEY = 'ganymede_agent';
