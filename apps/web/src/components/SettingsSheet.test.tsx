import { render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import {
  BrowserCredentialStore,
  KeychainCredentialStore,
  loadAgentSettings,
  saveAgentSettings,
  DEFAULT_SETTINGS,
} from '@ganymede-ui/agent/settings';
import { SettingsSheet, type AgentModels } from './SettingsSheet';
import { ALLOW_NOTIFICATIONS_LABEL } from './AllowNotifications';
import {
  NOTIFY_ASKS_LABEL,
  notifyAsksEnabled,
  resetNotifySettingsForTests,
  setNotifyAsksEnabled,
} from '../lib/journal-notify-settings';
import { resetThemeForTests } from '../lib/app-theme';
import {
  PYODIDE_INSTALL_PACKAGES_LABEL,
  loadPyodideSettings,
  savePyodideSettings,
} from '../lib/pyodide-settings';

function fakeModels() {
  return {
    modelIds: vi.fn(() => ['claude-sonnet-5-5', 'claude-haiku-5-5']),
    testModel: vi.fn(async () => ({ ok: true, message: 'Claude Sonnet 5.5 answered.' })),
    modelsFor: vi.fn(),
  } as unknown as AgentModels & { testModel: ReturnType<typeof vi.fn> };
}

function renderSheet() {
  const store = new BrowserCredentialStore(sessionStorage, localStorage);
  const models = fakeModels();
  const loadModels = vi.fn(async () => models);
  const onClose = vi.fn();
  const { unmount } = render(
    <SettingsSheet onClose={onClose} store={store} loadModels={loadModels} />,
  );
  return { store, models, loadModels, onClose, unmount };
}

const toggle = () => screen.getByRole('checkbox', { name: 'Turn on the agent' });
const save = () => screen.getByRole('button', { name: 'Save' });

beforeEach(() => {
  localStorage.clear();
  sessionStorage.clear();
  resetThemeForTests();
  resetNotifySettingsForTests();
});

describe('SettingsSheet', () => {
  it('starts with the agent off and loads nothing', () => {
    const { loadModels } = renderSheet();
    expect(toggle()).not.toBeChecked();
    expect(screen.queryByRole('combobox', { name: 'Provider' })).not.toBeInTheDocument();
    expect(loadModels).not.toHaveBeenCalled();
  });

  it('turns the agent on with a session key', async () => {
    const { store, loadModels, onClose } = renderSheet();
    await userEvent.click(toggle());
    expect(loadModels).toHaveBeenCalledOnce();
    expect(screen.getByRole('combobox', { name: 'Provider' })).toHaveValue('anthropic');
    await userEvent.type(screen.getByPlaceholderText('Anthropic API key'), ' sk-ant ');
    await userEvent.click(save());

    expect(onClose).toHaveBeenCalled();
    expect(loadAgentSettings()).toEqual({ ...DEFAULT_SETTINGS, enabled: true });
    expect(await store.read('anthropic')).toEqual({ type: 'api_key', key: 'sk-ant' });
    expect(store.remembered('anthropic')).toBe(false);
    expect(JSON.stringify({ ...localStorage })).not.toContain('sk-ant');
  });

  it('remembers the key when asked', async () => {
    const { store } = renderSheet();
    await userEvent.click(toggle());
    await userEvent.type(screen.getByPlaceholderText('Anthropic API key'), 'sk-ant');
    await userEvent.click(screen.getByRole('checkbox', { name: /Remember the key/ }));
    await userEvent.click(save());
    expect(store.remembered('anthropic')).toBe(true);
  });

  it('shows the saved settings and key', async () => {
    saveAgentSettings({ ...DEFAULT_SETTINGS, enabled: true, provider: 'openai', model: 'gpt-5' });
    const seed = new BrowserCredentialStore(sessionStorage, localStorage);
    await seed.setKey('openai', 'sk-openai', true);
    renderSheet();
    expect(toggle()).toBeChecked();
    expect(screen.getByRole('combobox', { name: 'Provider' })).toHaveValue('openai');
    expect(screen.getByRole('combobox', { name: 'Model' })).toHaveValue('gpt-5');
    await waitFor(() =>
      expect(screen.getByPlaceholderText('OpenAI API key')).toHaveValue('sk-openai'),
    );
    expect(screen.getByRole('checkbox', { name: /Remember the key/ })).toBeChecked();
  });

  it('sets up a local server', async () => {
    renderSheet();
    await userEvent.click(toggle());
    await userEvent.selectOptions(screen.getByRole('combobox', { name: 'Provider' }), 'local');
    const model = screen.getByRole('combobox', { name: 'Model' });
    expect(model).toHaveValue('llama3.1');
    await userEvent.clear(model);
    await userEvent.type(model, 'qwen3');
    const server = screen.getByRole('textbox', { name: 'Server' });
    await userEvent.clear(server);
    await userEvent.type(server, 'http://localhost:1234/v1');
    expect(screen.getByPlaceholderText('Optional')).toBeInTheDocument();
    expect(screen.getByText(/OLLAMA_ORIGINS=/)).toBeInTheDocument();
    await userEvent.click(save());
    expect(loadAgentSettings()).toEqual({
      ...DEFAULT_SETTINGS,
      enabled: true,
      provider: 'local',
      model: 'qwen3',
      baseUrl: 'http://localhost:1234/v1',
    });
  });

  it('configures approval mode and safety-valve auto-run limit (#1121)', async () => {
    renderSheet();
    await userEvent.click(toggle());
    const approvals = screen.getByRole('combobox', { name: 'Approvals' });
    expect(approvals).toHaveValue('ask');
    expect(
      screen.queryByRole('spinbutton', { name: 'Pause after auto-runs per request' }),
    ).not.toBeInTheDocument();

    await userEvent.selectOptions(approvals, 'notebook');
    const limit = screen.getByRole('spinbutton', { name: 'Pause after auto-runs per request' });
    expect(limit).toHaveValue(8);
    await userEvent.clear(limit);
    await userEvent.type(limit, '15');
    await userEvent.click(save());

    expect(loadAgentSettings()).toMatchObject({
      enabled: true,
      approvalMode: 'notebook',
      maxAutoRuns: 15,
    });
  });

  it('sets up an external OpenAI-compatible server', async () => {
    const { store, models } = renderSheet();
    await userEvent.click(toggle());
    const provider = screen.getByRole('combobox', { name: 'Provider' });
    await userEvent.selectOptions(provider, 'openai-compatible');
    const model = screen.getByRole('combobox', { name: 'Model' });
    expect(model).toHaveValue('');
    expect(model).toHaveAttribute('placeholder', 'e.g. anthropic/claude-sonnet-4');
    const server = screen.getByRole('textbox', { name: 'Server' });
    expect(server).toHaveValue('');
    expect(server).toHaveAttribute('placeholder', 'https://openrouter.ai/api/v1');
    // Blank model/server cannot be tested before being filled in.
    await userEvent.click(screen.getByRole('button', { name: 'Test' }));
    expect(models.testModel).not.toHaveBeenCalled();

    await userEvent.type(model, 'anthropic/claude-sonnet-4');
    await userEvent.type(server, 'https://openrouter.ai/api/v1');
    // Switching to local resets Server to localhost; switching back clears it again.
    await userEvent.selectOptions(provider, 'local');
    const localServer = screen.getByRole('textbox', { name: 'Server' });
    expect(localServer).toHaveValue('http://localhost:11434/v1');
    expect(localServer).toHaveAttribute('placeholder', 'http://localhost:11434/v1');
    expect(screen.getByRole('combobox', { name: 'Model' })).not.toHaveAttribute('placeholder');
    await userEvent.selectOptions(provider, 'openai-compatible');
    expect(screen.getByRole('textbox', { name: 'Server' })).toHaveValue('');
    expect(screen.getByRole('combobox', { name: 'Model' })).toHaveValue('');

    await userEvent.type(
      screen.getByRole('combobox', { name: 'Model' }),
      'anthropic/claude-sonnet-4',
    );
    await userEvent.type(
      screen.getByRole('textbox', { name: 'Server' }),
      'https://openrouter.ai/api/v1',
    );
    await userEvent.type(
      screen.getByPlaceholderText('OpenAI-compatible server API key'),
      'sk-or-1',
    );
    expect(screen.getByText(/OpenRouter or Ollama Cloud/)).toBeInTheDocument();
    await userEvent.click(save());
    expect(loadAgentSettings()).toEqual({
      ...DEFAULT_SETTINGS,
      enabled: true,
      provider: 'openai-compatible',
      model: 'anthropic/claude-sonnet-4',
      baseUrl: 'https://openrouter.ai/api/v1',
    });
    expect(await store.read('openai-compatible')).toEqual({ type: 'api_key', key: 'sk-or-1' });
  });

  it('tests the unsaved settings and key', async () => {
    const { models, store } = renderSheet();
    await userEvent.click(toggle());
    await userEvent.type(screen.getByPlaceholderText('Anthropic API key'), 'sk-try');
    await userEvent.click(screen.getByRole('button', { name: 'Test' }));
    expect(await screen.findByRole('status')).toHaveTextContent('Claude Sonnet 5.5 answered.');
    const [settings, keys] = models.testModel.mock.calls[0]!;
    expect(settings).toMatchObject({ provider: 'anthropic', model: 'claude-sonnet-5-5' });
    expect(await keys.read('anthropic')).toEqual({ type: 'api_key', key: 'sk-try' });
    // Testing saves nothing.
    expect(await store.read('anthropic')).toBeUndefined();
  });

  it('lists the provider’s models', async () => {
    renderSheet();
    await userEvent.click(toggle());
    await waitFor(() => expect(document.querySelectorAll('#agent-models option')).toHaveLength(2));
  });

  it('closes on Cancel and Escape without saving', async () => {
    const { onClose } = renderSheet();
    await userEvent.click(toggle());
    await userEvent.click(screen.getByRole('button', { name: 'Cancel' }));
    await userEvent.keyboard('{Escape}');
    expect(onClose).toHaveBeenCalledTimes(2);
    expect(loadAgentSettings().enabled).toBe(false);
  });

  it('says when the agent fails to load', async () => {
    const store = new BrowserCredentialStore(sessionStorage, localStorage);
    render(
      <SettingsSheet
        onClose={vi.fn()}
        store={store}
        loadModels={() => Promise.reject(new Error('offline'))}
      />,
    );
    await userEvent.click(toggle());
    expect(await screen.findByText("The agent didn't load: offline")).toBeInTheDocument();
  });

  it('tests with trimmed values and reports a throw', async () => {
    const { models } = renderSheet();
    models.testModel.mockRejectedValueOnce(new Error('boom'));
    await userEvent.click(toggle());
    const model = screen.getByRole('combobox', { name: 'Model' });
    await userEvent.type(model, '  ');
    await userEvent.click(screen.getByRole('button', { name: 'Test' }));
    expect(await screen.findByRole('status')).toHaveTextContent('boom');
    expect(models.testModel.mock.calls[0]![0]).toMatchObject({ model: 'claude-sonnet-5-5' });
    expect(screen.getByRole('button', { name: 'Test' })).toBeEnabled();
  });

  it('offers to forget saved keys while off', async () => {
    const seed = new BrowserCredentialStore(sessionStorage, localStorage);
    await seed.setKey('anthropic', 'sk-a', true);
    await seed.setKey('google', 'sk-g', false);
    renderSheet();
    await userEvent.click(await screen.findByRole('button', { name: 'Forget saved keys' }));
    await waitFor(() => expect(localStorage.length + sessionStorage.length).toBe(0));
    expect(screen.queryByRole('button', { name: 'Forget saved keys' })).not.toBeInTheDocument();
  });

  it('stays open on a backdrop click', async () => {
    const { onClose } = renderSheet();
    await userEvent.click(document.querySelector('.sheet-backdrop')!);
    expect(onClose).not.toHaveBeenCalled();
  });

  it("doesn't test a blank server URL", async () => {
    const { models } = renderSheet();
    await userEvent.click(toggle());
    await userEvent.selectOptions(screen.getByRole('combobox', { name: 'Provider' }), 'local');
    await userEvent.clear(screen.getByRole('textbox', { name: 'Server' }));
    await userEvent.click(screen.getByRole('button', { name: 'Test' }));
    expect(models.testModel).not.toHaveBeenCalled();
  });

  it("doesn't test or save a blank model", async () => {
    const { models, onClose } = renderSheet();
    await userEvent.click(toggle());
    const model = screen.getByRole('combobox', { name: 'Model' });
    await userEvent.clear(model);
    await userEvent.type(model, '   ');
    await userEvent.click(screen.getByRole('button', { name: 'Test' }));
    await userEvent.click(save());
    expect(models.testModel).not.toHaveBeenCalled();
    expect(onClose).not.toHaveBeenCalled();
  });

  it('drops a running test when the key changes', async () => {
    const { models } = renderSheet();
    let finish!: (r: { ok: boolean; message: string }) => void;
    models.testModel.mockImplementationOnce(() => new Promise(r => (finish = r)));
    await userEvent.click(toggle());
    await userEvent.click(screen.getByRole('button', { name: 'Test' }));
    await userEvent.type(screen.getByPlaceholderText('Anthropic API key'), 'sk-new');
    finish({ ok: true, message: 'stale answer' });
    await new Promise(r => setTimeout(r, 0));
    expect(screen.queryByRole('status')).not.toBeInTheDocument();
    const signal = models.testModel.mock.calls[0]![2] as AbortSignal;
    expect(signal.aborted).toBe(true);
  });

  it('keeps the Remember tick for a provider with no key yet', async () => {
    renderSheet();
    await userEvent.click(toggle());
    const remember = screen.getByRole('checkbox', { name: /Remember the key/ });
    await userEvent.click(remember);
    await userEvent.selectOptions(screen.getByRole('combobox', { name: 'Provider' }), 'google');
    await new Promise(r => setTimeout(r, 0));
    expect(screen.getByRole('checkbox', { name: /Remember the key/ })).toBeChecked();
  });

  it('asks browsers not to save the key as a password', async () => {
    renderSheet();
    await userEvent.click(toggle());
    expect(screen.getByPlaceholderText('Anthropic API key')).toHaveAttribute(
      'autocomplete',
      'new-password',
    );
  });

  it('offers no Remember in the apps, where the Keychain keeps keys', async () => {
    const items = new Map<string, string>();
    const store = new KeychainCredentialStore({
      postMessage: async body => {
        if (body.op === 'get') return items.get(body.provider) ?? null;
        items.set(body.provider, body.key);
        return null;
      },
    });
    const onClose = vi.fn();
    render(
      <SettingsSheet
        onClose={onClose}
        store={store}
        loadModels={vi.fn(async () => fakeModels())}
      />,
    );
    await userEvent.click(toggle());
    expect(screen.queryByRole('checkbox', { name: /Remember the key/ })).not.toBeInTheDocument();
    expect(screen.getByText(/keeps the key in the Keychain/)).toBeInTheDocument();
    await userEvent.type(screen.getByPlaceholderText('Anthropic API key'), 'sk-ant');
    await userEvent.click(save());
    expect(onClose).toHaveBeenCalled();
    expect(items.get('anthropic')).toBe('sk-ant');
    expect(JSON.stringify({ ...localStorage, ...sessionStorage })).not.toContain('sk-ant');
  });
});

describe('SettingsSheet code font', () => {
  it('saves the browser’s code font', async () => {
    const onClose = vi.fn();
    render(
      <SettingsSheet
        onClose={onClose}
        store={new BrowserCredentialStore(sessionStorage, localStorage)}
        loadModels={vi.fn()}
        codeFont={{
          setting: {
            font: 'system',
            size: null,
            ligatures: true,
            style: 'standard',
            markdown: 'system',
          },
          owner: 'page',
        }}
      />,
    );
    await userEvent.selectOptions(screen.getByRole('combobox', { name: 'Font' }), 'fira-code');
    await userEvent.click(screen.getByRole('checkbox', { name: 'Ligatures' }));
    await userEvent.selectOptions(
      screen.getByRole('combobox', { name: 'Style' }),
      'alternate-letters',
    );
    expect(screen.getByTestId('code-font-preview').style.fontFeatureSettings).toBe(
      '"cv01", "ss01", "ss03", "ss05", "calt" 0, "liga" 0, "dlig" 0',
    );
    // Monospace previews the font picked here, before Save.
    await userEvent.selectOptions(screen.getByRole('combobox', { name: 'Markdown font' }), 'mono');
    expect(screen.getByTestId('markdown-font-preview').style.fontFamily).toContain('Fira Code');
    await userEvent.selectOptions(screen.getByRole('combobox', { name: 'Markdown font' }), 'serif');
    expect(screen.getByTestId('markdown-font-preview').style.fontFamily).toContain('ui-serif');
    await userEvent.click(save());
    expect(JSON.parse(localStorage.getItem('ganymede-ui:code-font')!)).toEqual({
      font: 'fira-code',
      size: null,
      ligatures: false,
      style: 'alternate-letters',
      markdown: 'serif',
    });
    expect(onClose).toHaveBeenCalled();
  });

  it('leaves the code font to the app', () => {
    render(
      <SettingsSheet
        onClose={vi.fn()}
        store={new BrowserCredentialStore(sessionStorage, localStorage)}
        loadModels={vi.fn()}
        codeFont={{
          setting: {
            font: 'system',
            size: null,
            ligatures: true,
            style: 'standard',
            markdown: 'system',
          },
          owner: 'app',
        }}
      />,
    );
    expect(screen.queryByRole('combobox', { name: 'Font' })).not.toBeInTheDocument();
  });
});

describe('SettingsSheet theme (#856)', () => {
  it('previews live, persists on Save, and rolls back on Cancel', async () => {
    const onClose = vi.fn();
    const { unmount } = render(
      <SettingsSheet
        onClose={onClose}
        store={new BrowserCredentialStore(sessionStorage, localStorage)}
        loadModels={vi.fn()}
        theme={{ setting: { theme: 'ganymede', appearance: 'system' }, owner: 'page' }}
      />,
    );
    await userEvent.click(screen.getByRole('radio', { name: /Solarized/ }));
    await userEvent.click(screen.getByRole('radio', { name: 'Dark' }));
    expect(document.documentElement.dataset.theme).toBe('solarized');
    expect(document.documentElement.dataset.scheme).toBe('dark');

    // Cancel without saving reverts the live preview immediately before unmount.
    await userEvent.click(screen.getByRole('button', { name: 'Cancel' }));
    expect(onClose).toHaveBeenCalledOnce();
    expect(document.documentElement.dataset.theme).toBe('ganymede');
    unmount();
    expect(document.documentElement.dataset.theme).toBe('ganymede');
    expect(localStorage.getItem('ganymede-ui:theme')).toBeNull();

    // Unmounting directly without Cancel/Save still reverts an unsaved preview.
    const { unmount: unmountDirect } = render(
      <SettingsSheet
        onClose={vi.fn()}
        store={new BrowserCredentialStore(sessionStorage, localStorage)}
        loadModels={vi.fn()}
        theme={{ setting: { theme: 'ganymede', appearance: 'system' }, owner: 'page' }}
      />,
    );
    await userEvent.click(screen.getByRole('radio', { name: /Tahoe/ }));
    expect(document.documentElement.dataset.theme).toBe('tahoe');
    unmountDirect();
    expect(document.documentElement.dataset.theme).toBe('ganymede');

    // Saving persists the chosen theme and appearance.
    const onClose2 = vi.fn();
    render(
      <SettingsSheet
        onClose={onClose2}
        store={new BrowserCredentialStore(sessionStorage, localStorage)}
        loadModels={vi.fn()}
        theme={{ setting: { theme: 'ganymede', appearance: 'system' }, owner: 'page' }}
      />,
    );
    await userEvent.click(screen.getByRole('radio', { name: /Nord/ }));
    await userEvent.click(screen.getByRole('radio', { name: 'Dark' }));
    await userEvent.click(save());
    expect(onClose2).toHaveBeenCalledOnce();
    expect(JSON.parse(localStorage.getItem('ganymede-ui:theme')!)).toEqual({
      theme: 'nord',
      appearance: 'dark',
    });
    expect(document.documentElement.dataset.theme).toBe('nord');
    expect(document.documentElement.dataset.scheme).toBe('dark');
  });

  it('leaves theme selection to the app when owned natively', () => {
    render(
      <SettingsSheet
        onClose={vi.fn()}
        store={new BrowserCredentialStore(sessionStorage, localStorage)}
        loadModels={vi.fn()}
        theme={{ setting: { theme: 'tahoe', appearance: 'dark' }, owner: 'app' }}
      />,
    );
    expect(screen.queryByRole('radiogroup', { name: 'Theme' })).not.toBeInTheDocument();
  });
});

describe('SettingsSheet Python (Pyodide)', () => {
  const pkgToggle = () => screen.getByRole('checkbox', { name: PYODIDE_INSTALL_PACKAGES_LABEL });

  it('defaults to enabled, explains what it does, and persists OFF then ON', async () => {
    const { onClose, unmount } = renderSheet();
    expect(pkgToggle()).toBeChecked();
    expect(
      screen.getByText(/fetch packages from PyPI and the Pyodide package index/i),
    ).toBeInTheDocument();
    expect(screen.getByText(/always work offline/i)).toBeInTheDocument();

    await userEvent.click(pkgToggle());
    expect(pkgToggle()).not.toBeChecked();
    await userEvent.click(save());
    expect(onClose).toHaveBeenCalled();
    expect(loadPyodideSettings()).toEqual({ allowPackageInstalls: false });
    unmount();

    // Reopening shows the saved OFF state, and toggling back ON persists ON.
    renderSheet();
    expect(pkgToggle()).not.toBeChecked();
    await userEvent.click(pkgToggle());
    await userEvent.click(save());
    expect(loadPyodideSettings()).toEqual({ allowPackageInstalls: true });
  });

  it('offers "Allow notifications" in a browser that has not been asked', () => {
    class Fake {
      static permission: NotificationPermission = 'default';
    }
    vi.stubGlobal('Notification', Fake);
    try {
      renderSheet();
      expect(screen.getByRole('button', { name: ALLOW_NOTIFICATIONS_LABEL })).toBeInTheDocument();
    } finally {
      vi.unstubAllGlobals();
    }
  });

  it('discards an unsaved toggle on Cancel', async () => {
    savePyodideSettings({ allowPackageInstalls: true });
    renderSheet();
    await userEvent.click(pkgToggle());
    expect(pkgToggle()).not.toBeChecked();
    await userEvent.click(screen.getByRole('button', { name: 'Cancel' }));
    expect(loadPyodideSettings()).toEqual({ allowPackageInstalls: true });
  });

  it('leaves the Pyodide package setting to the native app when owned by the app', () => {
    render(
      <SettingsSheet
        onClose={vi.fn()}
        store={new BrowserCredentialStore(sessionStorage, localStorage)}
        loadModels={vi.fn()}
        pyodide={{ settings: { allowPackageInstalls: false }, owner: 'app' }}
      />,
    );
    expect(
      screen.queryByRole('checkbox', { name: PYODIDE_INSTALL_PACKAGES_LABEL }),
    ).not.toBeInTheDocument();
  });
});

describe('SettingsSheet journal notifications', () => {
  const askToggle = () => screen.getByRole('checkbox', { name: NOTIFY_ASKS_LABEL });

  it('is on by default and saves off, then on again', async () => {
    const { unmount } = renderSheet();
    expect(askToggle()).toBeChecked();
    await userEvent.click(askToggle());
    await userEvent.click(save());
    expect(notifyAsksEnabled()).toBe(false);
    unmount();

    renderSheet();
    expect(askToggle()).not.toBeChecked();
    await userEvent.click(askToggle());
    await userEvent.click(save());
    expect(notifyAsksEnabled()).toBe(true);
  });

  it('writes the setting only when the toggle was changed', async () => {
    renderSheet();
    // Another window turns it off while the sheet is open; Save without
    // touching the toggle must not turn it back on.
    setNotifyAsksEnabled(false);
    await userEvent.click(save());
    expect(notifyAsksEnabled()).toBe(false);
  });

  describe('in a browser', () => {
    class Fake {
      static permission: NotificationPermission = 'default';
      static requestPermission = vi.fn(async () => {
        Fake.permission = 'granted';
        return Fake.permission;
      });
    }
    beforeEach(() => {
      Fake.permission = 'default';
      Fake.requestPermission.mockClear();
      vi.stubGlobal('Notification', Fake);
    });
    afterEach(() => vi.unstubAllGlobals());

    it('asks for permission when the Allow notifications button is clicked', async () => {
      renderSheet();
      await userEvent.click(screen.getByRole('button', { name: ALLOW_NOTIFICATIONS_LABEL }));
      expect(Fake.requestPermission).toHaveBeenCalledOnce();
    });

    it('asks for permission when the toggle is turned on, not when it is turned off', async () => {
      renderSheet();
      await userEvent.click(askToggle());
      expect(Fake.requestPermission).not.toHaveBeenCalled();
      await userEvent.click(askToggle());
      expect(Fake.requestPermission).toHaveBeenCalledOnce();
    });
  });

  it('discards an unsaved toggle on Cancel', async () => {
    renderSheet();
    await userEvent.click(askToggle());
    await userEvent.click(screen.getByRole('button', { name: 'Cancel' }));
    expect(notifyAsksEnabled()).toBe(true);
  });
});
