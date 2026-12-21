import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import {
  APPROVAL_MODES,
  type AgentSettings,
  type ApprovalMode,
  DEFAULT_LOCAL_URL,
  DEFAULT_SETTINGS,
  MAX_MAX_AUTO_RUNS,
  MIN_MAX_AUTO_RUNS,
  PROVIDERS,
  type KeyStore,
  type ProviderId,
  approvalModeInfo,
  clampMaxAutoRuns,
  credentials as pageCredentials,
  keyOnly,
  loadAgentSettings,
  providerInfo,
  saveAgentSettings,
} from '@ganymede-ui/agent/settings';
import {
  type CrashReportsSetting,
  crashReportsSetting,
  saveCrashReports,
  sendTestReport,
} from '../lib/crash-reports';
import { applyTheme, saveThemeSetting, themeSetting, type ThemeSetting } from '../lib/app-theme';
import { codeFontSetting, saveCodeFont } from '../lib/code-font';
import {
  PYODIDE_INSTALL_PACKAGES_LABEL,
  type PyodideSettingState,
  pyodideSetting,
  savePyodideSettings,
} from '../lib/pyodide-settings';
import { requestBrowserPermission } from '../lib/journal-notify-deliver';
import {
  NOTIFY_ASKS_LABEL,
  notifyAsksEnabled,
  setNotifyAsksEnabled,
} from '../lib/journal-notify-settings';
import { AllowNotifications } from './AllowNotifications';
import { CodeFontSection } from './CodeFontSection';
import { OfflineSqlSection } from './OfflineSqlSection';
import { ThemeSection } from './ThemeSection';

/** The agent's runtime: pi-ai and its providers, loaded only once the agent is on. */
export type AgentModels = typeof import('@ganymede-ui/agent/models');
const loadAgentModels = (): Promise<AgentModels> => import('@ganymede-ui/agent/models');

type Props = {
  onClose(): void;
  /** For tests: the key store and the runtime loader. */
  store?: KeyStore;
  loadModels?: () => Promise<AgentModels>;
  /** For tests: the error-report setting as the page loaded it. */
  reports?: CrashReportsSetting;
  /** For tests: the code font setting as the page loaded it. */
  codeFont?: ReturnType<typeof codeFontSetting>;
  /** For tests: the theme setting as the page loaded it. */
  theme?: ReturnType<typeof themeSetting>;
  /** For tests: the Pyodide package-install setting as the page loaded it. */
  pyodide?: PyodideSettingState;
};

type Test = { state: 'running' } | { state: 'done'; ok: boolean; message: string };

/**
 * App settings: the optional agent (ganymede-ui#123), off or a provider,
 * model and key; DuckDB for offline SQL (#794); Python (Pyodide) package
 * installs (#294); and, in a browser, the theme (#856), code font (#354) and
 * error reports (#319).
 */
export function SettingsSheet({
  onClose,
  store = pageCredentials,
  loadModels = loadAgentModels,
  reports = crashReportsSetting(),
  codeFont: loadedFont = codeFontSetting(),
  theme: loadedTheme = themeSetting(),
  pyodide = pyodideSetting(),
}: Props) {
  const [theme, setTheme] = useState(loadedTheme.setting);
  const [notifyAsks, setNotifyAsks] = useState(notifyAsksEnabled);
  const initialNotifyAsksRef = useRef(notifyAsks);
  const initialThemeRef = useRef(loadedTheme.setting);
  const themeTouchedRef = useRef(false);
  const themeSavedRef = useRef(false);
  const [codeFont, setCodeFont] = useState(loadedFont.setting);
  const [allowPyodidePackages, setAllowPyodidePackages] = useState(
    pyodide.settings.allowPackageInstalls,
  );
  const [sendReports, setSendReports] = useState(reports.enabled);
  const [testSent, setTestSent] = useState(false);
  const [settings, setSettings] = useState<AgentSettings>(() => loadAgentSettings());
  const [maxAutoRunsText, setMaxAutoRunsText] = useState(() => String(settings.maxAutoRuns));
  const [key, setKey] = useState('');
  const [remember, setRemember] = useState(false);
  const [models, setModels] = useState<AgentModels>();
  const [test, setTest] = useState<Test>();
  const [error, setError] = useState<string>();
  const testAbort = useRef<AbortController>(undefined);
  const info = providerInfo(settings.provider);

  const previewTheme = (next: ThemeSetting) => {
    themeTouchedRef.current = true;
    setTheme(next);
    if (loadedTheme.owner === 'page') applyTheme(next);
  };

  const restoreThemePreview = useCallback(() => {
    if (loadedTheme.owner === 'page' && themeTouchedRef.current && !themeSavedRef.current) {
      themeTouchedRef.current = false;
      applyTheme(initialThemeRef.current);
    }
  }, [loadedTheme.owner]);

  const cancel = useCallback(() => {
    restoreThemePreview();
    onClose();
  }, [restoreThemePreview, onClose]);

  useEffect(() => restoreThemePreview, [restoreThemePreview]);

  // The provider's saved key, when the sheet opens and when the provider changes.
  useEffect(() => {
    let cancelled = false;
    void store.read(settings.provider).then(c => {
      if (cancelled) return;
      setKey(c?.type === 'api_key' ? (c.key ?? '') : '');
      // A provider with no key yet keeps the current tick.
      if (c) setRemember(store.remembered(settings.provider));
    });
    return () => {
      cancelled = true;
    };
  }, [store, settings.provider]);

  // The runtime, for the model list and the Test button, once the agent is on.
  useEffect(() => {
    if (!settings.enabled || models) return;
    let cancelled = false;
    loadModels().then(
      m => {
        if (cancelled) return;
        setError(undefined);
        setModels(m);
      },
      e => !cancelled && setError(`The agent didn't load: ${e instanceof Error ? e.message : e}`),
    );
    return () => {
      cancelled = true;
    };
  }, [settings.enabled, models, loadModels]);

  useEffect(() => () => testAbort.current?.abort(), []);

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (e.key !== 'Escape') return;
      e.preventDefault();
      e.stopPropagation();
      cancel();
    };
    window.addEventListener('keydown', onKey, true);
    return () => window.removeEventListener('keydown', onKey, true);
  }, [cancel]);

  const update = (patch: Partial<AgentSettings>) => {
    testAbort.current?.abort();
    setTest(undefined);
    setSettings(s => ({ ...s, ...patch }));
  };

  const pickProvider = (provider: ProviderId) => {
    const next = providerInfo(provider);
    update({
      provider,
      model: next.defaultModel,
      ...(next.needsBaseUrl ? { baseUrl: next.defaultBaseUrl } : {}),
    });
  };

  // The catalog depends on the provider alone, not on each keystroke.
  const { enabled, provider } = settings;
  const modelIds = useMemo(
    () =>
      models && enabled
        ? models.modelIds({ ...DEFAULT_SETTINGS, enabled, provider }, keyOnly(provider, ''))
        : [],
    [models, enabled, provider],
  );

  // Saved keys, offered for removal while the agent is off.
  const [savedKeys, setSavedKeys] = useState(0);
  useEffect(() => {
    if (enabled) return;
    let cancelled = false;
    void store.list().then(list => !cancelled && setSavedKeys(list.length));
    return () => {
      cancelled = true;
    };
  }, [store, enabled]);

  const forgetKeys = async () => {
    for (const { providerId } of await store.list()) await store.delete(providerId);
    setSavedKeys(0);
    setKey('');
    setRemember(false);
  };

  const trimmed = (): AgentSettings => {
    const parsedMax = Number.parseInt(maxAutoRunsText, 10);
    return {
      ...settings,
      model: settings.model.trim(),
      baseUrl: settings.baseUrl.trim(),
      maxAutoRuns: clampMaxAutoRuns(Number.isFinite(parsedMax) ? parsedMax : settings.maxAutoRuns),
    };
  };

  const form = useRef<HTMLFormElement>(null);

  const runTest = async () => {
    if (!models) return;
    // The same checks as Save: a blank server URL would make the OpenAI
    // client fall back to api.openai.com and send the key there.
    if (form.current && !form.current.reportValidity()) return;
    testAbort.current?.abort();
    const abort = new AbortController();
    testAbort.current = abort;
    setTest({ state: 'running' });
    let result: { ok: boolean; message: string };
    try {
      result = await models.testModel(
        trimmed(),
        keyOnly(settings.provider, key.trim()),
        abort.signal,
      );
    } catch (err) {
      result = { ok: false, message: err instanceof Error ? err.message : String(err) };
    }
    if (!abort.signal.aborted) setTest({ state: 'done', ...result });
  };

  const save = async (e: React.FormEvent) => {
    e.preventDefault();
    setError(undefined);
    const next = trimmed();
    try {
      if (next.enabled) await store.setKey(next.provider, key.trim(), remember);
      saveAgentSettings(next);
      if (reports.owner === 'page') saveCrashReports(sendReports);
      if (loadedTheme.owner === 'page') {
        themeSavedRef.current = true;
        saveThemeSetting(theme);
      }
      if (loadedFont.owner === 'page') saveCodeFont(codeFont);
      // Only a change is written, so Save doesn't undo what another window set meanwhile.
      if (notifyAsks !== initialNotifyAsksRef.current) setNotifyAsksEnabled(notifyAsks);
      if (pyodide.owner === 'page') {
        savePyodideSettings({ allowPackageInstalls: allowPyodidePackages });
      }
      onClose();
    } catch (err) {
      setError(`The key wasn't saved: ${err instanceof Error ? err.message : err}`);
    }
  };

  return (
    // No close on a backdrop click, as in the connect sheet: a text
    // selection dragged out of a field would end there and drop the edits.
    <div className="sheet-backdrop">
      <form
        ref={form}
        className="sheet settings-sheet"
        role="dialog"
        aria-labelledby="settings-title"
        onSubmit={save}
      >
        <h2 id="settings-title">Settings</h2>
        <section>
          <h3>Agent</h3>
          <div className="form-rows">
            <label className="check-row">
              <input
                type="checkbox"
                checked={settings.enabled}
                onChange={e => update({ enabled: e.target.checked })}
              />
              <span>Turn on the agent</span>
            </label>
            {!settings.enabled && (
              <p className="hint">
                An assistant that can edit and run this notebook, with a model you choose. Off until
                you turn it on; nothing of it loads until then.
                {savedKeys > 0 && (
                  <>
                    {' '}
                    Turning it off keeps your saved keys.{' '}
                    <button type="button" className="link-button" onClick={() => void forgetKeys()}>
                      Forget saved keys
                    </button>
                  </>
                )}
              </p>
            )}
            {settings.enabled && (
              <>
                <label>
                  <span>Provider</span>
                  <select
                    value={settings.provider}
                    onChange={e => pickProvider(e.target.value as ProviderId)}
                  >
                    {PROVIDERS.map(p => (
                      <option key={p.id} value={p.id}>
                        {p.name}
                      </option>
                    ))}
                  </select>
                </label>
                <label>
                  <span>Model</span>
                  <input
                    list="agent-models"
                    value={settings.model}
                    placeholder={
                      settings.provider === 'openai-compatible'
                        ? 'e.g. anthropic/claude-sonnet-4'
                        : undefined
                    }
                    required
                    pattern=".*\S.*"
                    title="A model name"
                    autoComplete="off"
                    spellCheck={false}
                    onChange={e => update({ model: e.target.value })}
                  />
                  <datalist id="agent-models">
                    {modelIds.map(id => (
                      <option key={id} value={id} />
                    ))}
                  </datalist>
                </label>
                {info.needsBaseUrl && (
                  <label>
                    <span>Server</span>
                    <input
                      type="url"
                      value={settings.baseUrl}
                      placeholder={
                        settings.provider === 'local'
                          ? DEFAULT_LOCAL_URL
                          : 'https://openrouter.ai/api/v1'
                      }
                      required
                      onChange={e => update({ baseUrl: e.target.value })}
                    />
                  </label>
                )}
                <label>
                  <span>Key</span>
                  <input
                    type="password"
                    // Keeps browsers from offering to save the key in the
                    // password manager, outside the storage the sheet describes.
                    autoComplete="new-password"
                    placeholder={info.needsKey ? `${info.name} API key` : 'Optional'}
                    value={key}
                    onChange={e => {
                      testAbort.current?.abort();
                      setTest(undefined);
                      setKey(e.target.value);
                    }}
                  />
                </label>
                {!store.persistent && (
                  <label className="check-row">
                    <input
                      type="checkbox"
                      checked={remember}
                      onChange={e => setRemember(e.target.checked)}
                    />
                    <span>Remember the key on this device</span>
                  </label>
                )}
                <p className="hint">
                  {settings.provider === 'local' ? (
                    <>
                      Ollama or LM Studio. Ollama answers this page only if it allows its origin:{' '}
                      <code>OLLAMA_ORIGINS={window.location.origin}</code>.
                    </>
                  ) : settings.provider === 'openai-compatible' ? (
                    <>
                      Any external OpenAI-compatible API, such as OpenRouter or Ollama Cloud. The
                      key goes only to the server above, from this page.
                    </>
                  ) : (
                    <>The key goes only to {info.name}, from this page.</>
                  )}{' '}
                  {store.persistent
                    ? 'The app keeps the key in the Keychain.'
                    : 'Without Remember, the key lasts until this tab closes. Remembered, any page on this origin can read it.'}
                </p>
                <div className="settings-test">
                  <button
                    type="button"
                    className="push-button"
                    disabled={!models || test?.state === 'running'}
                    onClick={() => void runTest()}
                  >
                    {test?.state === 'running' ? 'Testing…' : 'Test'}
                  </button>
                  {test?.state === 'done' && (
                    <span className={test.ok ? 'test-ok' : 'test-failed'} role="status">
                      {test.message}
                    </span>
                  )}
                </div>
                <label>
                  <span>Approvals</span>
                  <select
                    value={settings.approvalMode}
                    onChange={e => update({ approvalMode: e.target.value as ApprovalMode })}
                  >
                    {APPROVAL_MODES.map(m => (
                      <option key={m.id} value={m.id}>
                        {m.name}
                      </option>
                    ))}
                  </select>
                </label>
                {settings.approvalMode !== 'ask' && (
                  <label>
                    <span>Pause after</span>
                    <input
                      type="number"
                      min={MIN_MAX_AUTO_RUNS}
                      max={MAX_MAX_AUTO_RUNS}
                      step={1}
                      required
                      aria-label="Pause after auto-runs per request"
                      value={maxAutoRunsText}
                      onChange={e => setMaxAutoRunsText(e.target.value)}
                    />
                  </label>
                )}
                <p className="hint">
                  {approvalModeInfo(settings.approvalMode).description} Safety valves pause on
                  untrusted notebooks, 3 consecutive failures, the auto-run limit, and a best-effort
                  destructive-command check on <code>shell_run</code> (auto-run kernel code and
                  cells are not parsed). You can also switch modes per session in the Agent panel
                  header.
                </p>
              </>
            )}
          </div>
        </section>

        {loadedTheme.owner === 'page' && <ThemeSection value={theme} onChange={previewTheme} />}

        {loadedFont.owner === 'page' && <CodeFontSection value={codeFont} onChange={setCodeFont} />}

        <OfflineSqlSection />

        <section>
          <h3>Journals</h3>
          <div className="form-rows">
            <label className="check-row">
              <input
                type="checkbox"
                checked={notifyAsks}
                onChange={e => {
                  setNotifyAsks(e.target.checked);
                  // Turning it on is the one time a browser is asked for permission.
                  if (e.target.checked) void requestBrowserPermission();
                }}
              />
              <span>{NOTIFY_ASKS_LABEL}</span>
            </label>
            <p className="hint">
              Shows a notification when the agent in a journal asks you something, unless you are
              looking at that journal. Each journal has its own “Notify when finished” switch in its
              header. A browser asks for permission when you turn this on, or when you click Allow
              notifications.
            </p>
            <AllowNotifications />
          </div>
        </section>

        {pyodide.owner === 'page' && (
          <section>
            <h3>Python (Pyodide)</h3>
            <div className="form-rows">
              <label className="check-row">
                <input
                  type="checkbox"
                  checked={allowPyodidePackages}
                  onChange={e => setAllowPyodidePackages(e.target.checked)}
                />
                <span>{PYODIDE_INSTALL_PACKAGES_LABEL}</span>
              </label>
              <p className="hint">
                <code>%pip</code> and <code>micropip</code> fetch packages from PyPI and the Pyodide
                package index only when cell code installs them; bundled packages (
                <code>numpy</code>, <code>pandas</code>, <code>matplotlib</code>,{' '}
                <code>ipywidgets</code>) always work offline. Changes apply to newly started or
                restarted Python kernels.
              </p>
            </div>
          </section>
        )}

        {reports.owner === 'page' && (
          <section>
            <h3>Error reports</h3>
            <div className="form-rows">
              <label className="check-row">
                <input
                  type="checkbox"
                  checked={sendReports}
                  onChange={e => setSendReports(e.target.checked)}
                />
                <span>Send error reports</span>
              </label>
              <p className="hint">
                When this page fails, send the error and where in Ganymede&rsquo;s code it happened
                to Ganymede&rsquo;s Sentry, with the browser and OS. Never notebook content, paths
                under your home folder, server addresses or errors from your own code. An error
                message can name a file in your notebook folder.{' '}
                <a href="https://ganymede-server.com/docs/privacy" target="_blank" rel="noreferrer">
                  Privacy
                </a>
                . Takes effect when the page next loads.
              </p>
              {reports.enabled && (
                <div className="settings-test">
                  <button
                    type="button"
                    className="push-button"
                    disabled={testSent}
                    onClick={() => void sendTestReport(reports).then(setTestSent)}
                  >
                    Send a test report
                  </button>
                  {testSent && <span role="status">Sent.</span>}
                </div>
              )}
            </div>
          </section>
        )}

        {error && <p className="sheet-error">{error}</p>}

        <div className="sheet-buttons">
          <button type="button" className="push-button" onClick={cancel}>
            Cancel
          </button>
          <button type="submit" className="push-button primary">
            Save
          </button>
        </div>
      </form>
    </div>
  );
}
