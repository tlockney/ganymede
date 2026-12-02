// @vitest-environment node
import { describe, expect, it, vi } from 'vitest';
import {
  type AgentKeysHandler,
  BrowserCredentialStore,
  DEFAULT_SETTINGS,
  KeychainCredentialStore,
  adoptBrowserKeys,
  keyOnly,
  loadAgentSettings,
  onAgentSettingsChange,
  pageKeyStore,
  saveAgentSettings,
} from './settings';

/** Web Storage in memory. */
class MemoryStore implements Storage {
  private items = new Map<string, string>();
  get length() {
    return this.items.size;
  }
  clear() {
    this.items.clear();
  }
  getItem(key: string) {
    return this.items.get(key) ?? null;
  }
  key(index: number) {
    return [...this.items.keys()][index] ?? null;
  }
  removeItem(key: string) {
    this.items.delete(key);
  }
  setItem(key: string, value: string) {
    this.items.set(key, String(value));
  }
}

describe('agent settings', () => {
  it('are off by default', () => {
    expect(loadAgentSettings(new MemoryStore())).toEqual(DEFAULT_SETTINGS);
    expect(DEFAULT_SETTINGS.enabled).toBe(false);
  });

  it('round-trip through storage and tell listeners', () => {
    const store = new MemoryStore();
    let told = 0;
    const stop = onAgentSettingsChange(() => told++);
    const settings = {
      enabled: true,
      provider: 'local' as const,
      model: 'qwen3',
      baseUrl: 'http://localhost:1234/v1',
      approvalMode: 'notebook' as const,
      maxAutoRuns: 12,
    };
    saveAgentSettings(settings, store);
    stop();
    saveAgentSettings(settings, store);
    expect(loadAgentSettings(store)).toEqual(settings);
    expect(told).toBe(1);
  });

  it('fall back to defaults for malformed values', () => {
    const store = new MemoryStore();
    store.setItem(
      'ganymede-ui:agent',
      JSON.stringify({ enabled: 'yes', provider: 'acme', approvalMode: 'yolo', maxAutoRuns: 'x' }),
    );
    expect(loadAgentSettings(store)).toEqual(DEFAULT_SETTINGS);
    store.setItem('ganymede-ui:agent', '{not json');
    expect(loadAgentSettings(store)).toEqual(DEFAULT_SETTINGS);
    store.setItem('ganymede-ui:agent', JSON.stringify({ provider: 'google' }));
    expect(loadAgentSettings(store).model).toBe('gemini-3.5-flash');
    store.setItem('ganymede-ui:agent', JSON.stringify({ approvalMode: 'full', maxAutoRuns: 999 }));
    expect(loadAgentSettings(store)).toMatchObject({ approvalMode: 'full', maxAutoRuns: 50 });
    store.setItem('ganymede-ui:agent', JSON.stringify({ maxAutoRuns: 0 }));
    expect(loadAgentSettings(store).maxAutoRuns).toBe(1);
  });

  it('keeps blank model and base URL empty for openai-compatible servers', () => {
    const store = new MemoryStore();
    store.setItem(
      'ganymede-ui:agent',
      JSON.stringify({ enabled: true, provider: 'openai-compatible', model: '', baseUrl: '' }),
    );
    expect(loadAgentSettings(store)).toEqual({
      ...DEFAULT_SETTINGS,
      enabled: true,
      provider: 'openai-compatible',
      model: '',
      baseUrl: '',
    });
    const configured = {
      ...DEFAULT_SETTINGS,
      enabled: true,
      provider: 'openai-compatible' as const,
      model: 'anthropic/claude-sonnet-4',
      baseUrl: 'https://openrouter.ai/api/v1',
    };
    saveAgentSettings(configured, store);
    expect(loadAgentSettings(store)).toEqual(configured);
  });

  it('work without storage', () => {
    expect(loadAgentSettings(null)).toEqual(DEFAULT_SETTINGS);
    expect(() => saveAgentSettings(DEFAULT_SETTINGS, null)).not.toThrow();
  });

  it('notifies listeners on cross-tab window storage events and cleans up on last unsubscribe', () => {
    const handlers = new Set<(event: StorageEvent) => void>();
    const addEventListener = vi.fn((type: string, fn: (event: StorageEvent) => void) => {
      if (type === 'storage') handlers.add(fn);
    });
    const removeEventListener = vi.fn((type: string, fn: (event: StorageEvent) => void) => {
      if (type === 'storage') handlers.delete(fn);
    });
    vi.stubGlobal('window', { addEventListener, removeEventListener });

    const fire = (key: string | null) => {
      for (const fn of [...handlers]) fn({ key } as StorageEvent);
    };

    try {
      let a = 0;
      let b = 0;
      const unsubA = onAgentSettingsChange(() => a++);
      const unsubB = onAgentSettingsChange(() => b++);
      // Attached only once while multiple listeners subscribe.
      expect(addEventListener).toHaveBeenCalledTimes(1);

      fire('unrelated-key');
      expect([a, b]).toEqual([0, 0]);

      fire('ganymede-ui:agent');
      expect([a, b]).toEqual([1, 1]);

      // `key === null` signals localStorage.clear() across tabs.
      fire(null);
      expect([a, b]).toEqual([2, 2]);

      unsubA();
      expect(removeEventListener).not.toHaveBeenCalled();
      fire('ganymede-ui:agent');
      expect([a, b]).toEqual([2, 3]);

      unsubB();
      expect(removeEventListener).toHaveBeenCalledTimes(1);
      expect(handlers.size).toBe(0);
    } finally {
      vi.unstubAllGlobals();
    }
  });
});

describe('BrowserCredentialStore', () => {
  function stores() {
    const session = new MemoryStore();
    const local = new MemoryStore();
    return { session, local, keys: new BrowserCredentialStore(session, local) };
  }

  it('keeps a key in sessionStorage unless asked to remember it', async () => {
    const { session, local, keys } = stores();
    await keys.setKey('anthropic', 'sk-session', false);
    expect(session.getItem('ganymede-ui:agent-key:anthropic')).toContain('sk-session');
    expect(local.length).toBe(0);
    expect(keys.remembered('anthropic')).toBe(false);
    expect(await keys.read('anthropic')).toEqual({ type: 'api_key', key: 'sk-session' });

    await keys.setKey('anthropic', 'sk-local', true);
    expect(session.length).toBe(0);
    expect(local.getItem('ganymede-ui:agent-key:anthropic')).toContain('sk-local');
    expect(keys.remembered('anthropic')).toBe(true);
  });

  it('removes a key set to empty, and on delete', async () => {
    const { session, local, keys } = stores();
    await keys.setKey('openai', 'sk-1', true);
    await keys.setKey('openai', '', true);
    expect(await keys.read('openai')).toBeUndefined();
    await keys.setKey('openai', 'sk-2', false);
    await keys.delete('openai');
    expect(session.length + local.length).toBe(0);
  });

  it('lists providers without their keys', async () => {
    const { keys } = stores();
    await keys.setKey('anthropic', 'sk-a', true);
    await keys.setKey('google', 'sk-g', false);
    const list = await keys.list();
    expect(list).toEqual(
      expect.arrayContaining([
        { providerId: 'anthropic', type: 'api_key' },
        { providerId: 'google', type: 'api_key' },
      ]),
    );
    expect(JSON.stringify(list)).not.toContain('sk-');
  });

  it('writes a modified key back where it lives', async () => {
    const { local, keys } = stores();
    await keys.setKey('anthropic', 'sk-old', true);
    const next = await keys.modify('anthropic', async current => {
      expect(current).toEqual({ type: 'api_key', key: 'sk-old' });
      return { type: 'api_key', key: 'sk-new' };
    });
    expect(next).toEqual({ type: 'api_key', key: 'sk-new' });
    expect(local.getItem('ganymede-ui:agent-key:anthropic')).toContain('sk-new');
    // Undefined leaves it as it was.
    expect(await keys.modify('anthropic', async () => undefined)).toEqual(next);
  });

  it('runs writes for a provider in order', async () => {
    const { keys } = stores();
    const order: number[] = [];
    await Promise.all([
      keys.modify('local', async () => {
        await new Promise(r => setTimeout(r, 10));
        order.push(1);
        return { type: 'api_key', key: 'one' };
      }),
      keys.modify('local', async current => {
        order.push(2);
        expect(current).toEqual({ type: 'api_key', key: 'one' });
        return current;
      }),
    ]);
    expect(order).toEqual([1, 2]);
  });

  it('keeps the old key when a write fails', async () => {
    const { session, local, keys } = stores();
    await keys.setKey('anthropic', 'sk-old', false);
    local.setItem = () => {
      throw new DOMException('full', 'QuotaExceededError');
    };
    await expect(keys.setKey('anthropic', 'sk-new', true)).rejects.toThrow('full');
    expect(session.getItem('ganymede-ui:agent-key:anthropic')).toContain('sk-old');
  });

  it('rejects a key when storage is blocked', async () => {
    const keys = new BrowserCredentialStore(null, null);
    await expect(keys.setKey('anthropic', 'sk', false)).rejects.toThrow(/blocks storage/);
    await expect(keys.setKey('anthropic', '', false)).resolves.toBeUndefined();
  });

  it('ignores entries that are not keys', async () => {
    const { session, keys } = stores();
    session.setItem('ganymede-ui:agent-key:anthropic', 'garbage');
    expect(await keys.read('anthropic')).toBeUndefined();
  });
});

describe('keyOnly', () => {
  it('holds one key for one provider', async () => {
    const store = keyOnly('anthropic', 'sk-test');
    expect(await store.read('anthropic')).toEqual({ type: 'api_key', key: 'sk-test' });
    expect(await store.read('openai')).toBeUndefined();
    expect(await keyOnly('local', '').read('local')).toBeUndefined();
  });
});

/** The apps' `agentKeys` handler, over a map instead of the Keychain. */
function fakeKeychain(fail?: string) {
  const items = new Map<string, string>();
  const handler: AgentKeysHandler = {
    postMessage: async body => {
      if (body.op === 'get') return items.get(body.provider) ?? null;
      if (fail) throw new Error(fail);
      if (body.key) items.set(body.provider, body.key);
      else items.delete(body.provider);
      return null;
    },
  };
  return { items, handler, keys: new KeychainCredentialStore(handler) };
}

describe('KeychainCredentialStore', () => {
  it('keeps keys in the app, always remembered', async () => {
    const { items, keys } = fakeKeychain();
    expect(keys.persistent).toBe(true);
    await keys.setKey('anthropic', 'sk-ant', false);
    await keys.setKey('openai-compatible', 'sk-or', false);
    expect(items.get('anthropic')).toBe('sk-ant');
    expect(items.get('openai-compatible')).toBe('sk-or');
    expect(await keys.read('anthropic')).toEqual({ type: 'api_key', key: 'sk-ant' });
    expect(await keys.read('openai-compatible')).toEqual({ type: 'api_key', key: 'sk-or' });
    expect(keys.remembered('anthropic')).toBe(true);
    expect(await keys.list()).toEqual([
      { providerId: 'anthropic', type: 'api_key' },
      { providerId: 'openai-compatible', type: 'api_key' },
    ]);
  });

  it('removes a key on an empty key or delete', async () => {
    const { items, keys } = fakeKeychain();
    await keys.setKey('openai', 'sk-1', true);
    await keys.setKey('openai', '', true);
    expect(items.has('openai')).toBe(false);
    await keys.setKey('google', 'g-1', true);
    await keys.delete('google');
    expect(await keys.read('google')).toBeUndefined();
  });

  it('writes back what modify returns', async () => {
    const { items, keys } = fakeKeychain();
    await keys.setKey('anthropic', 'sk-old', true);
    const next = await keys.modify('anthropic', async c => {
      expect(c).toEqual({ type: 'api_key', key: 'sk-old' });
      return { type: 'api_key', key: 'sk-new' };
    });
    expect(next).toEqual({ type: 'api_key', key: 'sk-new' });
    expect(items.get('anthropic')).toBe('sk-new');
  });

  it("rejects when the app can't save the key", async () => {
    const { keys } = fakeKeychain('The user name or passphrase you entered is not correct.');
    await expect(keys.setKey('anthropic', 'sk', true)).rejects.toThrow(/passphrase/);
  });
});

describe('pageKeyStore', () => {
  it('uses the Keychain in the apps and browser storage elsewhere', () => {
    expect(pageKeyStore({ postMessage: async () => null })).toBeInstanceOf(KeychainCredentialStore);
    expect(pageKeyStore(undefined)).toBeInstanceOf(BrowserCredentialStore);
  });

  it('moves a key left in web storage into the Keychain when it makes the Keychain store', async () => {
    const local = new MemoryStore();
    const browser = new BrowserCredentialStore(new MemoryStore(), local);
    await browser.setKey('anthropic', 'sk-old', true);
    const { items, handler } = fakeKeychain();
    pageKeyStore(handler, browser);
    await vi.waitFor(() => expect(local.length).toBe(0));
    expect(items.get('anthropic')).toBe('sk-old');
  });
});

describe('adoptBrowserKeys', () => {
  it('moves a key an older build left in web storage into the Keychain, and clears it there', async () => {
    const local = new MemoryStore();
    const session = new MemoryStore();
    const browser = new BrowserCredentialStore(session, local);
    await browser.setKey('anthropic', 'sk-old', true);
    await browser.setKey('openai', 'sk-tab', false);
    const { items, keys } = fakeKeychain();
    items.set('openai', 'sk-keychain');
    await adoptBrowserKeys(keys, browser);
    expect(items.get('anthropic')).toBe('sk-old');
    // The Keychain's own key wins.
    expect(items.get('openai')).toBe('sk-keychain');
    expect(local.length).toBe(0);
    expect(session.length).toBe(0);
  });

  it('keeps a key in web storage when the Keychain refuses it', async () => {
    const local = new MemoryStore();
    const browser = new BrowserCredentialStore(new MemoryStore(), local);
    await browser.setKey('google', 'g-1', true);
    const { keys } = fakeKeychain('denied');
    await adoptBrowserKeys(keys, browser);
    expect(local.getItem('ganymede-ui:agent-key:google')).toContain('g-1');
  });
});
