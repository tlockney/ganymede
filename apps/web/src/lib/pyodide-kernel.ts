import type { Contents, KernelMessage } from '@jupyterlab/services';
import type { IKernel } from '@jupyterlite/services';
// Import the kernel module directly rather than the package barrel (`lib/index.js`),
// which re-exports `comlink.worker.js` and `coincident.worker.js` and would
// execute their top-level worker RPC handlers on `window` in dev/test builds.
import { PyodideKernel } from '@jupyterlite/pyodide-kernel/lib/kernel';
import type { IPyodideWorkerKernel } from '@jupyterlite/pyodide-kernel/lib/tokens';
import assets from 'virtual:pyodide-assets';
import { PYODIDE_INSTALL_PACKAGES_LABEL } from './pyodide-settings';
import coincidentWorkerUrl from './pyodide-coincident.worker?worker&url';

export const PYODIDE_KERNEL_NAME = 'python';
/** POSIX SIGINT written into Pyodide's interrupt buffer to raise `KeyboardInterrupt`. */
export const PYODIDE_SIGINT = 2;

export const PYODIDE_KERNEL_SPEC = {
  name: PYODIDE_KERNEL_NAME,
  display_name: 'Python (Pyodide)',
  language: 'python',
  argv: [],
  resources: {},
};

export interface PyodideAssetUrls {
  pyodideUrl: string;
  lockFileUrl: string;
  pipliteWheelUrl: string;
  pipliteAllJsonUrl: string;
  pyodideCdnAllJsonUrl: string;
}

export interface GanymedePyodideKernelOptions extends PyodideKernel.IOptions {
  /** Whether `%pip` / `micropip` may fetch unbundled packages from the internet (#294). */
  allowPackageInstalls?: boolean;
  /** Same-origin `/pyodide/` URL prefix that stays allowed when internet installs are off. */
  localPyodidePrefix?: string;
  /** Shared interrupt buffer passed to Pyodide's `setInterruptBuffer` (#295). */
  interruptBuffer?: Int32Array;
}

/** Whether this page can allocate a `SharedArrayBuffer` for in-place Python interrupts. */
export function canInterruptInPlace(): boolean {
  return (
    globalThis.crossOriginIsolated === true && typeof globalThis.SharedArrayBuffer === 'function'
  );
}

/** Resolves the bundled Pyodide asset paths against `baseHref` (the page URL). */
export function resolvePyodideAssets(
  baseHref: string = typeof location !== 'undefined' ? location.href : 'http://localhost/',
  raw: PyodideAssetUrls = assets,
): PyodideAssetUrls {
  const at = (url: string) => new URL(url, baseHref).href;
  return {
    pyodideUrl: at(raw.pyodideUrl),
    lockFileUrl: at(raw.lockFileUrl),
    pipliteWheelUrl: at(raw.pipliteWheelUrl),
    pipliteAllJsonUrl: at(raw.pipliteAllJsonUrl),
    pyodideCdnAllJsonUrl: at(raw.pyodideCdnAllJsonUrl),
  };
}

/**
 * Python initialization snippet run once inside the Pyodide Worker right after
 * `pyodide_kernel` boots (before any user cell runs) to enforce Ganymede's
 * package-install policy (#294):
 * - Hooks both `piplite` (`%pip install`) and direct `micropip.install(...)` so
 *   both obey the same setting and resolve PEP 503-normalized names against the
 *   local wheel index and (when enabled) the matching Pyodide 314 CDN index.
 * - When internet installs are off, blocks remote index lookups and remote wheel
 *   downloads with a clear error naming the Settings toggle while keeping
 *   bundled packages and `emfs:` local wheels working.
 * - Restores IPython's `execution_count` and input history so the first user
 *   cell sees a clean `In [1]` and empty namespace.
 */
export function buildPackagePolicyScript(
  allowPackageInstalls: boolean,
  localPyodidePrefix: string,
): string {
  const pyAllow = allowPackageInstalls ? 'True' : 'False';
  const pySetting = JSON.stringify(PYODIDE_INSTALL_PACKAGES_LABEL);
  const pyPrefix = JSON.stringify(localPyodidePrefix);

  return [
    'def _ganymede_setup_package_policy():',
    '    import json',
    '    import posixpath',
    '    import re',
    '    from urllib.parse import unquote, urljoin, urlparse',
    '    import micropip._compat as _mp_compat',
    '    import micropip.package_index as _mp_index',
    '    import piplite.piplite as _pl',
    `    setting_name = ${pySetting}`,
    `    allow_internet = ${pyAllow}`,
    `    local_prefix = ${pyPrefix}`,
    '    base = urlparse(local_prefix)',
    '    base_origin = (base.scheme, base.netloc)',
    '    base_path = posixpath.normpath(unquote(base.path).replace("\\\\", "/"))',
    '    if not base_path.endswith("/"):',
    '        base_path += "/"',
    '    class PackageInstallDisabledError(RuntimeError):',
    '        pass',
    '    def _disabled_error(target):',
    '        return PackageInstallDisabledError(',
    '            f\'{target!r} could not be installed: "{setting_name}" is turned off in Settings. \'',
    '            f\'Turn on "{setting_name}" in Settings and restart the Python kernel to install \'',
    '            "packages that are not bundled with Ganymede."',
    '        )',
    '    def _norm(name):',
    '        return re.sub(r"[-_.]+", "-", name).lower()',
    '    def _is_local_url(url):',
    '        parsed = urlparse(url)',
    '        if parsed.scheme == "emfs":',
    '            return True',
    '        if parsed.scheme in ("http", "https"):',
    '            if (parsed.scheme, parsed.netloc) != base_origin:',
    '                return False',
    '            norm_path = posixpath.normpath(unquote(parsed.path).replace("\\\\", "/"))',
    '            return norm_path.startswith(base_path)',
    '        return False',
    '    compat = _mp_compat.compatibility_layer',
    '    orig_fetch_bytes = getattr(compat, "_ganymede_orig_fetch_bytes", compat.fetch_bytes)',
    '    orig_fetch_string = getattr(',
    '        compat, "_ganymede_orig_fetch_string_and_headers", compat.fetch_string_and_headers',
    '    )',
    '    compat._ganymede_orig_fetch_bytes = orig_fetch_bytes',
    '    compat._ganymede_orig_fetch_string_and_headers = orig_fetch_string',
    '    async def _guarded_fetch_bytes(url, kwargs):',
    '        if (not allow_internet or _pl._PIPLITE_DISABLE_PYPI) and not _is_local_url(url):',
    '            raise _disabled_error(url)',
    '        return await orig_fetch_bytes(url, kwargs)',
    '    async def _guarded_fetch_string(url, kwargs):',
    '        if (not allow_internet or _pl._PIPLITE_DISABLE_PYPI) and not _is_local_url(url):',
    '            raise _disabled_error(url)',
    '        return await orig_fetch_string(url, kwargs)',
    '    compat.fetch_bytes = staticmethod(_guarded_fetch_bytes)',
    '    compat.fetch_string_and_headers = staticmethod(_guarded_fetch_string)',
    '    orig_mp_query = getattr(_pl, "_MP_QUERY_PACKAGE", _mp_index.query_package)',
    '    normalized_indices = {}',
    '    async def _lookup_piplite_urls(name, compat_layer, fetch_kwargs):',
    '        norm_name = _norm(name)',
    '        for piplite_url in list(_pl._PIPLITE_URLS):',
    '            if not piplite_url.split("?")[0].split("#")[0].endswith(_pl.ALL_JSON):',
    '                continue',
    '            by_norm = normalized_indices.get(piplite_url)',
    '            if by_norm is None:',
    '                index = _pl._PIPLITE_INDICES.get(piplite_url)',
    '                if not index:',
    '                    try:',
    '                        data, _headers = await compat_layer.fetch_string_and_headers(',
    '                            piplite_url, fetch_kwargs or {}',
    '                        )',
    '                        index = json.loads(data)',
    '                        _pl._PIPLITE_INDICES[piplite_url] = index',
    '                    except Exception:',
    '                        continue',
    '                by_norm = {_norm(k): v for k, v in (index or {}).items()}',
    '                normalized_indices[piplite_url] = by_norm',
    '            raw_pkg = by_norm.get(norm_name)',
    '            if not raw_pkg:',
    '                continue',
    '            releases = {}',
    '            for ver, artifacts in (raw_pkg.get("releases") or {}).items():',
    '                rewritten = []',
    '                for artifact in artifacts:',
    '                    entry = dict(artifact)',
    '                    url = entry.get("url", "")',
    '                    if url.startswith("."):',
    '                        resolved = urljoin(piplite_url, url)',
    '                        sha256 = (entry.get("digests") or {}).get("sha256")',
    '                        entry["url"] = f"{resolved}?sha256={sha256}" if sha256 else resolved',
    '                    rewritten.append(entry)',
    '                releases[ver] = rewritten',
    '            return _mp_index.ProjectInfo.from_json_api(',
    '                {"info": {"name": name}, "releases": releases}',
    '            )',
    '        return None',
    '    async def _ganymede_query_package(',
    '        name, index_urls=None, *, compat_layer, fetch_kwargs=None',
    '    ):',
    '        disabled = (not allow_internet) or bool(_pl._PIPLITE_DISABLE_PYPI)',
    '        default_urls = [',
    '            _mp_index.PYPI_URL if u == _mp_index.PYPI else u',
    '            for u in _mp_index.DEFAULT_INDEX_URLS',
    '        ]',
    '        raw_urls = (',
    '            [index_urls]',
    '            if isinstance(index_urls, str)',
    '            else (list(index_urls) if index_urls is not None else default_urls)',
    '        )',
    '        requested_urls = [',
    '            _mp_index.PYPI_URL if u == _mp_index.PYPI else u for u in raw_urls',
    '        ]',
    '        custom_index = requested_urls != default_urls',
    '        if disabled or not custom_index:',
    '            local_info = await _lookup_piplite_urls(name, compat_layer, fetch_kwargs)',
    '            if local_info is not None:',
    '                return local_info',
    '        if disabled:',
    '            raise _disabled_error(name)',
    '        if custom_index:',
    '            try:',
    '                return await orig_mp_query(',
    '                    name=name,',
    '                    index_urls=requested_urls,',
    '                    compat_layer=compat_layer,',
    '                    fetch_kwargs=fetch_kwargs,',
    '                )',
    '            except ValueError:',
    '                local_info = await _lookup_piplite_urls(name, compat_layer, fetch_kwargs)',
    '                if local_info is not None:',
    '                    return local_info',
    '                raise',
    '        return await orig_mp_query(',
    '            name=name,',
    '            index_urls=requested_urls,',
    '            compat_layer=compat_layer,',
    '            fetch_kwargs=fetch_kwargs,',
    '        )',
    '    _pl._query_package = _ganymede_query_package',
    '    _mp_index.query_package = _ganymede_query_package',
    '    ip = get_ipython()',
    '    if ip is not None:',
    '        ip.execution_count = 1',
    '        in_hist = ip.user_ns.get("In")',
    '        if isinstance(in_hist, list) and len(in_hist) > 1:',
    '            del in_hist[1:]',
    '        ih = ip.user_ns.get("_ih")',
    '        if isinstance(ih, list) and ih is not in_hist and len(ih) > 1:',
    '            del ih[1:]',
    '        hm = getattr(ip, "history_manager", None)',
    '        if hm is not None:',
    '            raw_hist = getattr(hm, "input_hist_raw", None)',
    '            if isinstance(raw_hist, list) and len(raw_hist) > 1:',
    '                del raw_hist[1:]',
    '            parsed_hist = getattr(hm, "input_hist_parsed", None)',
    '            if isinstance(parsed_hist, list) and parsed_hist is not in_hist and len(parsed_hist) > 1:',
    '                del parsed_hist[1:]',
    '            db_cache = getattr(hm, "db_input_cache", None)',
    '            if isinstance(db_cache, list):',
    '                db_cache.clear()',
    '            hm._i00 = hm._i = hm._ii = hm._iii = ""',
    '        for k in ("_i", "_ii", "_iii"):',
    '            if k in ip.user_ns:',
    '                ip.user_ns[k] = ""',
    '        ip.user_ns.pop("_i1", None)',
    '_ganymede_setup_package_policy()',
    'del _ganymede_setup_package_policy',
  ].join('\n');
}

/**
 * Tracks each kernel's Worker created during `super(options)` (`initWorker`)
 * without being overwritten by ES2022 class field initializers.
 */
const kernelWorkers = new WeakMap<GanymedePyodideKernel, Worker>();

/**
 * JupyterLite's Pyodide kernel configured for this app's bundled assets (#291),
 * user-controlled package-install policy (#294), and `SharedArrayBuffer`-backed
 * `KeyboardInterrupt` when cross-origin isolated (#295).
 */
export class GanymedePyodideKernel extends PyodideKernel {
  // Populated during `super(options)` via `initRemote()`; `declare` prevents
  // ES2022 class-field initialization from overwriting it after `super()`.
  declare private _remote: IPyodideWorkerKernel;
  private _rejectOnDispose?: () => void;
  private _policyReady: Promise<void>;
  private _interruptBuffer: Int32Array | undefined;
  private _executing = false;
  private _startupComplete = false;
  private _pendingStdin?: (value: string | undefined) => void;

  constructor(options: GanymedePyodideKernelOptions) {
    // Only adopt an interrupt buffer when the page is cross-origin isolated so
    // `canInterruptInPlace` and `initWorker` never disagree on non-isolated pages.
    const interruptBuffer = canInterruptInPlace()
      ? (options.interruptBuffer ?? new Int32Array(new SharedArrayBuffer(4)))
      : undefined;
    super({ ...options, interruptBuffer } as GanymedePyodideKernelOptions);
    this._interruptBuffer = interruptBuffer;

    const allowPackageInstalls = options.allowPackageInstalls ?? !options.disablePyPIFallback;
    const localPyodidePrefix =
      options.localPyodidePrefix ?? new URL('../', options.pyodideUrl).href;

    const disposed = new Promise<never>((_, reject) => {
      this._rejectOnDispose = () => reject(new Error(`${this.id} was disposed`));
    });
    disposed.catch(() => {});

    this._policyReady = Promise.race([
      super.ready
        .then(() => this._configurePackagePolicy(allowPackageInstalls, localPyodidePrefix))
        .then(() => {
          this._startupComplete = true;
        }),
      disposed,
    ]);
    // PyodideKernel.dispose() rejects this._ready when disposed before Pyodide
    // finishes loading; attach a handler so cancelling or switching backends
    // mid-startup never raises an unhandled promise rejection.
    this._policyReady.catch(() => {});
  }

  protected override initRemote(options: GanymedePyodideKernelOptions): IPyodideWorkerKernel {
    const remote = super.initRemote(options);
    this._remote = remote;
    if (options.interruptBuffer && canInterruptInPlace()) {
      const interruptBuffer = options.interruptBuffer;
      const coincidentRemote = remote as IPyodideWorkerKernel & {
        processStdinRequest?: (content: {
          prompt: string;
          password: boolean;
        }) => Promise<string | undefined>;
      };
      coincidentRemote.processStdinRequest = async content => {
        // If SIGINT was already signaled before the worker's stdin RPC reached
        // the main thread, wake the worker immediately without emitting an
        // orphaned input prompt or waiting on a new delegate (#295).
        if (this.isDisposed || Atomics.load(interruptBuffer, 0) !== 0) {
          return '';
        }
        this.inputRequest(content, this.parentHeader);
        return await new Promise<string | undefined>(resolve => {
          this._pendingStdin = resolve;
        });
      };
    }
    return remote;
  }

  /** Whether this kernel can interrupt running Python in place via `SharedArrayBuffer`. */
  get canInterruptInPlace(): boolean {
    return this._interruptBuffer !== undefined;
  }

  /** The shared interrupt buffer passed to `pyodide.setInterruptBuffer`, when isolated. */
  get interruptBuffer(): Int32Array | undefined {
    return this._interruptBuffer;
  }

  protected override initWorker(options: GanymedePyodideKernelOptions): Worker {
    const worker =
      options.interruptBuffer && canInterruptInPlace()
        ? new Worker(coincidentWorkerUrl, { type: 'module' })
        : super.initWorker(options);
    kernelWorkers.set(this, worker);
    return worker;
  }

  protected override initRemoteOptions(
    options: GanymedePyodideKernelOptions,
  ): IPyodideWorkerKernel.IOptions & { interruptBuffer?: Int32Array } {
    const remote = super.initRemoteOptions(options);
    return {
      ...remote,
      // PyodideKernel appends _pypi's allJSONUrl unconditionally; deduplicate
      // when options.pipliteUrls already carries the same bundled index URL.
      pipliteUrls: [...new Set(remote.pipliteUrls)],
      ...(options.interruptBuffer ? { interruptBuffer: options.interruptBuffer } : {}),
    };
  }

  override get ready(): Promise<void> {
    return this._policyReady;
  }

  override async handleMessage(msg: KernelMessage.IMessage): Promise<void> {
    if (this.isDisposed) return;
    // Clear any stale interrupt left by a late click before non-stdin requests
    // (completions, inspect, widget comms, execute) enter Python. Never clear
    // while an execution is already in flight (e.g. an incoming `input_reply`).
    if (!this._executing && msg.header.msg_type !== 'input_reply') {
      this._clearInterrupt();
    }
    return super.handleMessage(msg);
  }

  override async executeRequest(
    content: KernelMessage.IExecuteRequestMsg['content'],
  ): Promise<KernelMessage.IExecuteReplyMsg['content']> {
    await this.ready;
    if (this.isDisposed) {
      return { status: 'abort', execution_count: this.executionCount };
    }
    this._clearInterrupt();
    this._executing = true;
    try {
      return await super.executeRequest(content);
    } finally {
      this._executing = false;
      this._clearInterrupt();
    }
  }

  override async inputReply(content: KernelMessage.IInputReplyMsg['content']): Promise<void> {
    const value = 'value' in content ? content.value : undefined;
    const resolve = this._pendingStdin;
    this._pendingStdin = undefined;
    resolve?.(value);
    return super.inputReply(content);
  }

  /**
   * Signals `SIGINT` (2) through the shared interrupt buffer so Pyodide raises
   * `KeyboardInterrupt` in place, waking any pending `input()` call as well.
   * Returns `false` when the kernel isn't cross-origin isolated or is disposed.
   */
  interrupt(): boolean {
    if (this.isDisposed || !this._interruptBuffer) return false;
    // Do not signal SIGINT before startup's package-policy setup finishes, so
    // an early click cannot abort `_configurePackagePolicy` with KeyboardInterrupt.
    if (!this._startupComplete) return true;
    Atomics.store(this._interruptBuffer, 0, PYODIDE_SIGINT);
    // If Python is blocked in `input()` (`Atomics.wait` in coincident), resolve
    // the stdin delegate so the Worker wakes up and `checkInterrupt()` throws.
    void this.inputReply({ status: 'ok', value: '' });
    return true;
  }

  /** Terminates the underlying Worker immediately (used before fallback restart). */
  terminateWorker(): void {
    const worker = kernelWorkers.get(this);
    if (!worker) return;
    kernelWorkers.delete(this);
    worker.terminate();
  }

  override dispose(): void {
    if (this.isDisposed) return;
    this._clearInterrupt();
    this._interruptBuffer = undefined;
    kernelWorkers.delete(this);
    // Unblock any pending stdin promise so nothing hangs after disposal.
    void this.inputReply({ status: 'ok', value: '' });
    this._rejectOnDispose?.();
    super.dispose();
  }

  private _clearInterrupt(): void {
    if (this._interruptBuffer) {
      Atomics.store(this._interruptBuffer, 0, 0);
    }
  }

  private async _configurePackagePolicy(
    allowPackageInstalls: boolean,
    localPyodidePrefix: string,
  ): Promise<void> {
    if (this.isDisposed) return;
    // Defense-in-depth: ensure the interrupt buffer is zero before running the
    // internal policy-setup snippet.
    this._clearInterrupt();
    const code = buildPackagePolicyScript(allowPackageInstalls, localPyodidePrefix);
    const parent = {
      header: {
        msg_id: 'ganymede-package-policy',
        msg_type: 'execute_request',
        username: '',
        session: '',
        date: '',
        version: '5.3',
      },
      parent_header: {},
      metadata: {},
      content: { code, silent: true, store_history: false },
      channel: 'shell',
    };
    const res: KernelMessage.IExecuteReplyMsg['content'] = await this._remote.execute(
      { code, silent: true, store_history: false },
      parent,
    );
    if (this.isDisposed) return;
    if (!res || res.status !== 'ok') {
      const detail =
        res && res.status === 'error'
          ? [res.ename, res.evalue].filter(Boolean).join(': ')
          : `unexpected status: ${res ? res.status : 'empty reply'}`;
      throw new Error(`Failed to configure Python package install policy: ${detail}`);
    }
  }
}

export function createPyodideKernel(
  options: IKernel.IOptions & {
    contentsManager: Contents.IManager;
    browsingContextId?: string;
    mountDrive: boolean;
    allowPackageInstalls?: boolean;
  },
): GanymedePyodideKernel {
  const allowPackageInstalls = options.allowPackageInstalls ?? true;
  const resolved = resolvePyodideAssets();
  const localPyodidePrefix = new URL('../', resolved.pyodideUrl).href;
  const pipliteUrls = allowPackageInstalls
    ? [resolved.pipliteAllJsonUrl, resolved.pyodideCdnAllJsonUrl]
    : [resolved.pipliteAllJsonUrl];

  return new GanymedePyodideKernel({
    ...options,
    pyodideUrl: resolved.pyodideUrl,
    pipliteWheelUrl: resolved.pipliteWheelUrl,
    pipliteUrls,
    disablePyPIFallback: !allowPackageInstalls,
    allowPackageInstalls,
    localPyodidePrefix,
    loadPyodideOptions: {
      lockFileURL: resolved.lockFileUrl,
      packages: [],
    },
  });
}
