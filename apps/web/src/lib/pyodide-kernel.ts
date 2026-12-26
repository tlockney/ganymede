import { KernelMessage, type Contents } from '@jupyterlab/services';
import { UUID } from '@lumino/coreutils';
import { wrap } from 'comlink';
import type { IKernel } from '@jupyterlite/services';
// Import the kernel module directly rather than the package barrel (`lib/index.js`),
// which re-exports `comlink.worker.js` and `coincident.worker.js` and would
// execute their top-level worker RPC handlers on `window` in dev/test builds.
import { PyodideKernel } from '@jupyterlite/pyodide-kernel/lib/kernel';
import type { IPyodideWorkerKernel } from '@jupyterlite/pyodide-kernel/lib/tokens';
import assets from 'virtual:pyodide-assets';
import { decodeCoincidentMessage, encodeCoincidentMessage } from './coincident-buffers';
import {
  PYODIDE_DEBUG_INFO,
  PYODIDE_DEBUG_REPLY_KEY,
  PYODIDE_DEBUG_REQUEST_KEY,
  type PyodideDebugReply,
  type PyodideDebugReplyEnvelope,
  type PyodideDebugRequestEnvelope,
} from './pyodide-inspector';
import {
  PYODIDE_INTERRUPT_KEY,
  SUBSHELL_CONTROL_TYPES,
  SUBSHELL_FEATURE,
  SUBSHELL_LIGHT_TYPES,
} from './pyodide-subshells';
import { PYODIDE_INSTALL_PACKAGES_LABEL } from './pyodide-settings';
import coincidentWorkerUrl from './pyodide-coincident.worker?worker&url';
import comlinkWorkerUrl from './pyodide-comlink.worker?worker&url';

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
  /**
   * Notebook folder path relative to `/drive` (e.g. `""` or `"Ganymede/trips"`),
   * applied safely with `JSON.stringify` instead of upstream's `location` string
   * interpolation (#292).
   */
  initialDirectory?: string;
  /** Run parameters (`GANYMEDE_PARAMS` JSON text) exposed in `os.environ` (#292). */
  params?: string;
  /** Called when a caller awaits `ready` before Pyodide finishes loading (#292). */
  onWaitingForReady?: () => void;
}

export interface WrapDriveContentsOptions {
  /**
   * Server contents folder to chroot `/drive` into (e.g. `"Users/alice/trips"`
   * on macOS or `"Ganymede/trips"` on iOS). Every DriveFS request is resolved
   * strictly beneath `root`, and returned `Contents.IModel.path` values have
   * `root` stripped so Python sees `/drive` as the notebook's folder and can
   * never access parent or sibling directories (#292, #557).
   */
  root?: string;
}

function hasControlChar(value: string): boolean {
  for (let i = 0; i < value.length; i++) {
    const code = value.charCodeAt(i);
    if (code < 0x20 || code === 0x7f) return true;
  }
  return false;
}

const ENCODED_TRAVERSAL_RE = /%(?:2e|2f|5c|0[0-9a-f]|1[0-9a-f]|7f)/i;

/**
 * Validates and normalizes a path arriving from JupyterLite's `DriveFS` before
 * it ever reaches `@jupyterlab/services`'s `ContentsManager` (whose `URLExt.join`
 * collapses `..` segments out of `/api/contents/` into arbitrary `/api/*`
 * routes, #292, #557).
 *
 * Allows at most one leading `/` because `DriveFS.normalizePath('/drive/foo')`
 * strips `/drive` and produces `'/foo'` (and `''` for `'/drive'`), and always
 * returns a clean relative path with no leading or trailing slash.
 */
export function validateSafeDrivePath(
  rawPath: string,
  options: { allowEmpty?: boolean; allowLeadingSlash?: boolean } = {},
): string {
  const { allowEmpty = true, allowLeadingSlash = true } = options;
  if (typeof rawPath !== 'string') {
    throw new Error('Invalid DriveFS path: expected a string');
  }
  if (hasControlChar(rawPath)) {
    throw new Error('Invalid DriveFS path: control character not allowed');
  }
  if (rawPath.includes('\\')) {
    throw new Error('Invalid DriveFS path: backslash not allowed');
  }
  if (rawPath.startsWith('//')) {
    throw new Error('Invalid DriveFS path: empty leading segment not allowed');
  }
  if (rawPath.startsWith('/') && !allowLeadingSlash) {
    throw new Error('Invalid DriveFS path: leading slash not allowed');
  }
  const stripped = rawPath.startsWith('/') ? rawPath.slice(1) : rawPath;
  if (stripped === '') {
    if (!allowEmpty) {
      throw new Error('Invalid DriveFS path: path must not be empty');
    }
    return '';
  }
  const segments = stripped.split('/');
  for (let i = 0; i < segments.length; i++) {
    const seg = segments[i]!;
    if (seg === '' || seg === '.' || seg === '..') {
      throw new Error(`Invalid DriveFS path segment: ${JSON.stringify(seg)}`);
    }
    if (i === 0 && (seg.includes(':') || /%3a/i.test(seg))) {
      throw new Error(`Invalid DriveFS drive prefix in path: ${JSON.stringify(rawPath)}`);
    }
    if (ENCODED_TRAVERSAL_RE.test(seg)) {
      throw new Error(`Invalid DriveFS path: encoded traversal in ${JSON.stringify(rawPath)}`);
    }
  }
  return segments.join('/');
}

/**
 * Validates a non-empty confined root folder (e.g. `"Users/alice/trips"` or
 * `"Ganymede/trips"`). Returns `null` when empty, leading/trailing-slash, or
 * unsafe so DriveFS is never mounted on `/` or an invalid location (#292, #557).
 */
export function normalizeConfinedRoot(rawRoot: string | undefined): string | null {
  if (!rawRoot || typeof rawRoot !== 'string') return null;
  try {
    return validateSafeDrivePath(rawRoot, {
      allowEmpty: false,
      allowLeadingSlash: false,
    });
  } catch {
    return null;
  }
}

function validateCheckpointId(checkpointID: string): string {
  if (
    typeof checkpointID !== 'string' ||
    checkpointID.length === 0 ||
    checkpointID.includes('/') ||
    checkpointID.includes('\\') ||
    checkpointID === '.' ||
    checkpointID === '..' ||
    hasControlChar(checkpointID) ||
    ENCODED_TRAVERSAL_RE.test(checkpointID)
  ) {
    throw new Error('Invalid checkpoint id');
  }
  return checkpointID;
}

function stripConfinedRoot(model: Contents.IModel, root: string): Contents.IModel {
  if (!model || typeof model !== 'object') return model;
  const prefix = `${root}/`;
  const relativize = (p: string): string => {
    if (p === root) return '';
    if (p.startsWith(prefix)) return p.slice(prefix.length);
    return p;
  };
  const nextPath = typeof model.path === 'string' ? relativize(model.path) : model.path;
  if (model.type === 'directory' && Array.isArray(model.content)) {
    return {
      ...model,
      path: nextPath,
      content: model.content.map(entry =>
        entry && typeof entry === 'object' && typeof entry.path === 'string'
          ? { ...entry, path: relativize(entry.path) }
          : entry,
      ),
    };
  }
  return { ...model, path: nextPath };
}

/**
 * Wraps a stock `Contents.IManager` for JupyterLite's `DriveContentsProcessor`:
 * - Validates every path-taking method (`get`, `getDownloadUrl`, `newUntitled`,
 *   `delete`, `rename`, `overwrite`, `save`, `copy`, checkpoints) against `.` /
 *   `..` segments, encoded traversal, backslashes, control bytes, empty
 *   segments, and `:` drive prefixes so DriveFS can never escape `/api/contents/`.
 * - When `options.root` is set, chroots `/drive` strictly beneath `root` and
 *   strips `root` from returned `Contents.IModel` paths (#292, #557).
 * - Normalizes `DriveContentsProcessor.mknod` empty file writes and `format: 'json'`
 *   file saves for Ganymede's contents API.
 */
export function wrapDriveContents(
  contents: Contents.IManager,
  options: WrapDriveContentsOptions = {},
): Contents.IManager {
  let root: string | undefined;
  if (options.root !== undefined) {
    const normalized = normalizeConfinedRoot(options.root);
    if (!normalized) {
      throw new Error(`Invalid confined DriveFS root: ${JSON.stringify(options.root)}`);
    }
    root = normalized;
  }

  const resolve = (rawPath: string, allowRoot = true): string => {
    const rel = validateSafeDrivePath(rawPath, { allowEmpty: allowRoot });
    if (root === undefined) return rel;
    const joined = rel ? `${root}/${rel}` : root;
    if (joined !== root && !joined.startsWith(`${root}/`)) {
      throw new Error(`Path escapes confined root: ${JSON.stringify(rawPath)}`);
    }
    return joined;
  };

  const mapModel = (model: Contents.IModel): Contents.IModel =>
    root !== undefined ? stripConfinedRoot(model, root) : model;

  return new Proxy(contents, {
    get(target, prop) {
      switch (prop) {
        case 'get':
          return async (localPath: string, fetchOptions?: Contents.IFetchOptions) =>
            mapModel(await target.get(resolve(localPath, true), fetchOptions));
        case 'getDownloadUrl':
          return async (localPath: string) => target.getDownloadUrl(resolve(localPath, false));
        case 'newUntitled':
          return async (createOptions?: Contents.ICreateOptions) => {
            const dir = resolve(createOptions?.path ?? '', true);
            return mapModel(await target.newUntitled({ ...createOptions, path: dir }));
          };
        case 'delete':
          return async (localPath: string) => target.delete(resolve(localPath, false));
        case 'rename':
          return async (oldPath: string, newPath: string) =>
            mapModel(await target.rename(resolve(oldPath, false), resolve(newPath, false)));
        case 'overwrite':
          return target.overwrite
            ? async (oldPath: string, newPath: string) =>
                mapModel(await target.overwrite!(resolve(oldPath, false), resolve(newPath, false)))
            : undefined;
        case 'save':
          return async (
            localPath: string,
            saveOptions?: Partial<Contents.IModel> & Partial<Contents.IContentProvisionOptions>,
          ) => {
            const resolved = resolve(localPath, false);
            let nextOptions = saveOptions;
            if (nextOptions) {
              // Strip caller-supplied `path` so the PUT payload cannot diverge from `resolved`.
              const { path: _ignoredPath, ...rest } = nextOptions;
              nextOptions = rest;
              if (nextOptions.type === 'file') {
                if (nextOptions.content === undefined) {
                  nextOptions = {
                    ...nextOptions,
                    content: '',
                    format: nextOptions.format ?? 'text',
                  };
                } else if (nextOptions.format === 'json') {
                  nextOptions = {
                    ...nextOptions,
                    content:
                      typeof nextOptions.content === 'string'
                        ? nextOptions.content
                        : JSON.stringify(nextOptions.content),
                    format: 'text',
                  };
                }
              }
            }
            return mapModel(await target.save(resolved, nextOptions));
          };
        case 'copy':
          return async (localPath: string, toDir: string) =>
            mapModel(await target.copy(resolve(localPath, false), resolve(toDir, true)));
        case 'createCheckpoint':
          return async (localPath: string) => target.createCheckpoint(resolve(localPath, false));
        case 'listCheckpoints':
          return async (localPath: string) => target.listCheckpoints(resolve(localPath, false));
        case 'restoreCheckpoint':
          return async (localPath: string, checkpointID: string) =>
            target.restoreCheckpoint(resolve(localPath, false), validateCheckpointId(checkpointID));
        case 'deleteCheckpoint':
          return async (localPath: string, checkpointID: string) =>
            target.deleteCheckpoint(resolve(localPath, false), validateCheckpointId(checkpointID));
        default: {
          const value = Reflect.get(target, prop, target);
          return typeof value === 'function' ? value.bind(target) : value;
        }
      }
    },
  });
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
export interface PackagePolicyScriptOptions {
  /** Folder relative to `/drive` to `os.chdir` into when `mountDrive` is true. */
  initialDirectory?: string;
  mountDrive?: boolean;
  /** `GANYMEDE_PARAMS` JSON text to expose in `os.environ`, when provided. */
  params?: string;
}

export function buildPackagePolicyScript(
  allowPackageInstalls: boolean,
  localPyodidePrefix: string,
  extra: PackagePolicyScriptOptions = {},
): string {
  const pyAllow = allowPackageInstalls ? 'True' : 'False';
  const pySetting = JSON.stringify(PYODIDE_INSTALL_PACKAGES_LABEL);
  const pyPrefix = JSON.stringify(localPyodidePrefix);
  const envLines: string[] = [];
  if (extra.mountDrive && extra.initialDirectory) {
    const cleaned = extra.initialDirectory.replace(/^\/+/, '');
    if (cleaned) {
      envLines.push(
        '    import os as _os',
        `    _target = "/drive/" + ${JSON.stringify(cleaned)}`,
        '    if _os.path.isdir(_target):',
        '        _os.chdir(_target)',
      );
    }
  }
  if (extra.params !== undefined) {
    envLines.push(
      '    import os as _os',
      `    _os.environ["GANYMEDE_PARAMS"] = ${JSON.stringify(extra.params)}`,
    );
  }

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
    ...envLines,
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

function unknownSubshell(id: string) {
  return {
    status: 'error',
    ename: 'SubshellNotFound',
    evalue: `Unknown subshell: ${id}`,
    traceback: [],
  };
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
  private _send: (msg: KernelMessage.IMessage) => void;
  private _rejectOnDispose?: () => void;
  private _policyReady: Promise<void>;
  private _interruptBuffer: Int32Array | undefined;
  private _executing = false;
  // The running cell's header, for the status after a subshell's (#1277).
  private _cellHeader?: KernelMessage.IHeader;
  private _startupComplete = false;
  private _pendingStdin?: (value: string | undefined) => void;
  private _onWaitingForReady?: () => void;
  private _debugSeq = 0;
  private _debugReqId = 0;
  private _pendingDebug = new Map<number, (reply: PyodideDebugReply) => void>();
  // Gone with this instance, so a restart forgets every subshell (#1277).
  private _subshells = new Set<string>();

  private readonly _onWorkerDebugMessage = (ev: MessageEvent): void => {
    const data = ev?.data as Partial<PyodideDebugReplyEnvelope> | null | undefined;
    const reply = data?.[PYODIDE_DEBUG_REPLY_KEY];
    if (!reply || typeof reply !== 'object' || typeof reply.id !== 'number') return;
    const resolve = this._pendingDebug.get(reply.id);
    if (!resolve) return;
    this._pendingDebug.delete(reply.id);
    resolve(reply);
  };

  constructor(options: GanymedePyodideKernelOptions) {
    // Only adopt an interrupt buffer when the page is cross-origin isolated so
    // `canInterruptInPlace` and `initWorker` never disagree on non-isolated pages.
    const interruptBuffer = canInterruptInPlace()
      ? (options.interruptBuffer ?? new Int32Array(new SharedArrayBuffer(4)))
      : undefined;
    const superOptions: GanymedePyodideKernelOptions = {
      ...options,
      interruptBuffer,
      ...(options.initialDirectory !== undefined ? { location: '' } : {}),
    };
    super(superOptions);
    this._send = options.sendMessage;
    this._interruptBuffer = interruptBuffer;
    this._onWaitingForReady = options.onWaitingForReady;
    kernelWorkers.get(this)?.addEventListener('message', this._onWorkerDebugMessage);

    const allowPackageInstalls = options.allowPackageInstalls ?? !options.disablePyPIFallback;
    const localPyodidePrefix =
      options.localPyodidePrefix ?? new URL('../', options.pyodideUrl).href;
    const startupExtra: PackagePolicyScriptOptions = {
      initialDirectory: options.initialDirectory,
      mountDrive: Boolean(options.mountDrive),
      params: options.params,
    };

    const disposed = new Promise<never>((_, reject) => {
      this._rejectOnDispose = () => reject(new Error(`${this.id} was disposed`));
    });
    disposed.catch(() => {});

    this._policyReady = Promise.race([
      super.ready
        .then(() =>
          this._configurePackagePolicy(allowPackageInstalls, localPyodidePrefix, startupExtra),
        )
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

  /**
   * Whether this kernel's Worker speaks coincident (in-place interrupt) rather
   * than Comlink. `initWorker` and `initRemote` both ask this, so they pick the
   * same transport. The library's own `initRemote` keys on `crossOriginIsolated`
   * alone, so an isolated page without `SharedArrayBuffer` needs our Comlink
   * path (#1311).
   */
  private useCoincident(options: GanymedePyodideKernelOptions): boolean {
    return Boolean(options.interruptBuffer) && canInterruptInPlace();
  }

  /** Talks Comlink to the worker, as the library's non-isolated branch does (#1311). */
  private initComlinkRemote(options: GanymedePyodideKernelOptions): IPyodideWorkerKernel {
    // The library's private members, reached through one narrow cast.
    const lib = this as unknown as {
      _worker: Worker;
      _ready: { resolve(): void; reject(reason: unknown): void };
      _logger(entry: unknown): void;
      _processWorkerMessage(msg: unknown): void;
      _processLogMessage(msg: unknown): void;
    };
    // The library types the wrapped worker as `IPyodideWorkerKernel` too.
    const remote = wrap<IPyodideWorkerKernel>(lib._worker) as unknown as IPyodideWorkerKernel;
    lib._worker.addEventListener('message', ev => {
      const data = (ev as MessageEvent).data as
        { _kernelMessage?: unknown; _logMessage?: unknown } | undefined;
      if (typeof data?._kernelMessage !== 'undefined') {
        lib._processWorkerMessage(data._kernelMessage);
      } else if (typeof data?._logMessage !== 'undefined') {
        lib._processLogMessage(data._logMessage);
      }
    });
    remote
      .initialize(this.initRemoteOptions(options))
      .then(() => lib._ready.resolve())
      .catch((err: Error) => {
        // The library assigns `_logger` after `initRemote`, so read it here.
        lib._logger({
          payload: { type: 'text', level: 'critical', data: err.message },
          kernelId: this.id,
        });
        lib._ready.reject(err.message);
      });
    return remote;
  }

  protected override initRemote(options: GanymedePyodideKernelOptions): IPyodideWorkerKernel {
    if (!this.useCoincident(options)) {
      const comlinkRemote = this.initComlinkRemote(options);
      this._remote = comlinkRemote;
      return comlinkRemote;
    }
    const remote = super.initRemote(options);
    this._remote = remote;
    if (options.interruptBuffer) {
      const interruptBuffer = options.interruptBuffer;
      const coincidentRemote = remote as IPyodideWorkerKernel & {
        processWorkerMessage?: (msg: unknown) => void;
        processStdinRequest?: (content: {
          prompt: string;
          password: boolean;
        }) => Promise<string | undefined>;
      };
      // `coincident`'s Proxy `get` trap creates a worker-bound RPC stub rather
      // than returning the previously assigned handler, so invoke `PyodideKernel`'s
      // `_processWorkerMessage` directly after decoding tagged binary buffers (#292).
      const processWorkerMessage = (
        this as unknown as { _processWorkerMessage(msg: unknown): void }
      )._processWorkerMessage.bind(this);
      coincidentRemote.processWorkerMessage = msg => {
        processWorkerMessage(decodeCoincidentMessage(msg));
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

  /** Whether Pyodide bootstrap and Ganymede's startup script have completed. */
  get isReady(): boolean {
    return this._startupComplete;
  }

  protected override initWorker(options: GanymedePyodideKernelOptions): Worker {
    const worker = new Worker(
      this.useCoincident(options) ? coincidentWorkerUrl : comlinkWorkerUrl,
      { type: 'module' },
    );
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
    if (!this._startupComplete && !this.isDisposed) {
      this._onWaitingForReady?.();
    }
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
    // Intercept `debug_request` before `BaseKernel.handleMessage` so
    // `this._parent`/`this._parentHeader` stay intact, while still emitting
    // `iopub` `status: busy`/`idle` required by `@jupyterlab/services`'s
    // `KernelControlFutureHandler.done` (`untrackRequestStatuses()` keeps
    // `debug_request` out of `kernel.statusChanged`, #1119).
    if (msg.header.msg_type === 'debug_request') {
      await this._handleDebugRequest(msg);
      return;
    }
    // Subshell messages also stay clear of `BaseKernel.handleMessage`, which
    // would make them the parent of a cell waiting to start (#1277).
    if (SUBSHELL_CONTROL_TYPES.has(msg.header.msg_type)) {
      this._handleSubshellControl(msg);
      return;
    }
    const subshellId = msg.header.subshell_id;
    if (subshellId) {
      if (!this._subshells.has(subshellId)) {
        this._rejectUnknownSubshell(msg, subshellId);
        return;
      }
      // Anything else (an execution, completion, …) takes its turn as usual.
      if (SUBSHELL_LIGHT_TYPES.has(msg.header.msg_type)) {
        await this._handleSubshellShell(msg);
        return;
      }
    }
    return super.handleMessage(msg);
  }

  override async kernelInfoRequest(): Promise<KernelMessage.IInfoReplyMsg['content']> {
    await this.ready;
    const info = await super.kernelInfoRequest();
    const rawFeatures = (info as { supported_features?: unknown }).supported_features;
    const features = Array.isArray(rawFeatures)
      ? rawFeatures.filter((f): f is string => typeof f === 'string')
      : [];
    const supported_features = [...new Set([...features, 'variable_inspector', SUBSHELL_FEATURE])];
    return {
      ...info,
      debugger: false,
      supported_features,
    } as unknown as KernelMessage.IInfoReplyMsg['content'];
  }

  override async executeRequest(
    content: KernelMessage.IExecuteRequestMsg['content'],
  ): Promise<KernelMessage.IExecuteReplyMsg['content']> {
    this._cellHeader = this.parentHeader;
    try {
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
    } finally {
      this._cellHeader = undefined;
    }
  }

  override async commOpen(msg: KernelMessage.ICommOpenMsg): Promise<void> {
    if (this.canInterruptInPlace) {
      return await this._remote.commOpen(
        encodeCoincidentMessage(msg),
        encodeCoincidentMessage(this._commParent(msg)),
      );
    }
    return await this._remote.commOpen(msg, this._commParent(msg));
  }

  override async commMsg(msg: KernelMessage.ICommMsgMsg): Promise<void> {
    if (this.canInterruptInPlace) {
      return await this._remote.commMsg(
        encodeCoincidentMessage(msg),
        encodeCoincidentMessage(this._commParent(msg)),
      );
    }
    return await this._remote.commMsg(msg, this._commParent(msg));
  }

  override async commClose(msg: KernelMessage.ICommCloseMsg): Promise<void> {
    if (this.canInterruptInPlace) {
      return await this._remote.commClose(
        encodeCoincidentMessage(msg),
        encodeCoincidentMessage(this._commParent(msg)),
      );
    }
    return await this._remote.commClose(msg, this._commParent(msg));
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
    // A cell that is awaiting runs no Python to see the signal (#1277).
    if (this._executing) {
      kernelWorkers.get(this)?.postMessage({ [PYODIDE_INTERRUPT_KEY]: true });
    }
    // If Python is blocked in `input()` (`Atomics.wait` in coincident), resolve
    // the stdin delegate so the Worker wakes up and `checkInterrupt()` throws.
    void this.inputReply({ status: 'ok', value: '' });
    return true;
  }

  /** Terminates the underlying Worker immediately (used before fallback restart). */
  terminateWorker(): void {
    const worker = kernelWorkers.get(this);
    this._cancelPendingDebug('Python worker was terminated.');
    if (!worker) return;
    worker.removeEventListener('message', this._onWorkerDebugMessage);
    kernelWorkers.delete(this);
    worker.terminate();
  }

  override dispose(): void {
    if (this.isDisposed) return;
    this._clearInterrupt();
    this._interruptBuffer = undefined;
    this._cancelPendingDebug(`${this.id} was disposed`);
    const worker = kernelWorkers.get(this);
    worker?.removeEventListener('message', this._onWorkerDebugMessage);
    kernelWorkers.delete(this);
    // Unblock any pending stdin promise so nothing hangs after disposal.
    void this.inputReply({ status: 'ok', value: '' });
    this._rejectOnDispose?.();
    super.dispose();
  }

  /**
   * The parent of a comm message entering Python: itself on a subshell, else
   * `this.parent`, which `handleMessage` set to it.
   */
  private _commParent(msg: KernelMessage.IMessage): KernelMessage.IMessage {
    return msg.header.subshell_id ? msg : (this.parent as KernelMessage.IMessage);
  }

  /**
   * The statuses around a subshell's messages. Clients take each as the
   * kernel's own state (the server does for `comm_msg`'s), so beside a running
   * cell the `idle` a sender waits for is followed by the cell's `busy` again.
   */
  private _sendStatus(msg: KernelMessage.IMessage, executionState: 'busy' | 'idle'): void {
    if (this.isDisposed) return;
    const send = (parent: KernelMessage.IHeader, state: 'busy' | 'idle') =>
      this._send(
        KernelMessage.createMessage({
          channel: 'iopub',
          msgType: 'status',
          session: parent.session,
          parentHeader: parent,
          content: { execution_state: state },
        }),
      );
    send(msg.header, executionState);
    if (executionState === 'idle' && this._cellHeader) send(this._cellHeader, 'busy');
  }

  private _sendReply(
    channel: 'shell' | 'control',
    msg: KernelMessage.IMessage,
    content: unknown,
  ): void {
    if (this.isDisposed) return;
    this._send(
      KernelMessage.createMessage({
        channel,
        msgType: msg.header.msg_type.replace(/_request$/, '_reply') as KernelMessage.MessageType,
        session: msg.header.session,
        parentHeader: msg.header,
        content,
      } as unknown as Parameters<typeof KernelMessage.createMessage>[0]),
    );
  }

  private _handleSubshellControl(msg: KernelMessage.IMessage): void {
    const id = (msg.content as { subshell_id?: unknown }).subshell_id;
    let content: Record<string, unknown>;
    if (msg.header.msg_type === 'create_subshell_request') {
      const created = UUID.uuid4();
      this._subshells.add(created);
      content = { status: 'ok', subshell_id: created };
    } else if (msg.header.msg_type === 'list_subshell_request') {
      content = { status: 'ok', subshell_id: [...this._subshells] };
    } else if (typeof id === 'string' && this._subshells.delete(id)) {
      content = { status: 'ok' };
    } else {
      content = unknownSubshell(String(id));
    }
    this._sendStatus(msg, 'busy');
    this._sendReply('control', msg, content);
    this._sendStatus(msg, 'idle');
  }

  /** An error reply for a request; a comm message has none, so only statuses. */
  private _rejectUnknownSubshell(msg: KernelMessage.IMessage, id: string): void {
    this._sendStatus(msg, 'busy');
    if (msg.header.msg_type.endsWith('_request')) {
      const execution =
        msg.header.msg_type === 'execute_request' ? { execution_count: this.executionCount } : {};
      this._sendReply('shell', msg, { ...unknownSubshell(id), ...execution });
    }
    this._sendStatus(msg, 'idle');
  }

  private async _handleSubshellShell(msg: KernelMessage.IMessage): Promise<void> {
    this._sendStatus(msg, 'busy');
    try {
      await this.ready;
      switch (msg.header.msg_type) {
        case 'comm_open':
          await this.commOpen(msg as KernelMessage.ICommOpenMsg);
          break;
        case 'comm_msg':
          await this.commMsg(msg as KernelMessage.ICommMsgMsg);
          break;
        case 'comm_close':
          await this.commClose(msg as KernelMessage.ICommCloseMsg);
          break;
        case 'comm_info_request':
          this._sendReply(
            'shell',
            msg,
            await this._remote.commInfo(
              msg.content as KernelMessage.ICommInfoRequestMsg['content'],
              msg,
            ),
          );
          break;
        case 'kernel_info_request':
          this._sendReply('shell', msg, await this.kernelInfoRequest());
          break;
      }
    } finally {
      this._sendStatus(msg, 'idle');
    }
  }

  private _cancelPendingDebug(message: string): void {
    for (const [id, resolve] of this._pendingDebug) {
      resolve({ id, success: false, message });
    }
    this._pendingDebug.clear();
  }

  private async _handleDebugRequest(msg: KernelMessage.IMessage): Promise<void> {
    const content = (msg.content ?? {}) as {
      seq?: unknown;
      command?: unknown;
      arguments?: unknown;
    };
    const command = typeof content.command === 'string' ? content.command : '';
    const requestSeq = typeof content.seq === 'number' ? content.seq : 0;
    const args =
      content.arguments &&
      typeof content.arguments === 'object' &&
      !Array.isArray(content.arguments)
        ? (content.arguments as Record<string, unknown>)
        : {};
    const session = msg.header.session ?? '';

    const sendStatus = (executionState: 'busy' | 'idle') => {
      if (this.isDisposed) return;
      this._send(
        KernelMessage.createMessage({
          channel: 'iopub',
          msgType: 'status',
          session,
          parentHeader: msg.header,
          content: { execution_state: executionState },
        }),
      );
    };

    const sendReply = (payload: {
      success: boolean;
      body?: Record<string, unknown>;
      message?: string;
    }) => {
      if (this.isDisposed) return;
      this._send(
        KernelMessage.createMessage({
          channel: 'control',
          msgType: 'debug_reply',
          session,
          parentHeader: msg.header,
          content: {
            type: 'response',
            request_seq: requestSeq,
            seq: ++this._debugSeq,
            command,
            success: payload.success,
            ...(payload.body !== undefined ? { body: payload.body } : {}),
            ...(payload.message !== undefined ? { message: payload.message } : {}),
          } as KernelMessage.IDebugReplyMsg['content'],
        }),
      );
    };

    sendStatus('busy');
    try {
      if (command === 'debugInfo') {
        sendReply({ success: true, body: { ...PYODIDE_DEBUG_INFO } });
        return;
      }

      if (
        command !== 'inspectVariables' &&
        command !== 'variables' &&
        command !== 'richInspectVariables'
      ) {
        sendReply({
          success: false,
          message: command ? `Unsupported debug command: ${command}` : 'Missing debug command',
        });
        return;
      }

      try {
        await this.ready;
      } catch (err) {
        sendReply({
          success: false,
          message: err instanceof Error ? err.message : String(err),
        });
        return;
      }
      if (this.isDisposed) return;
      if (!this._executing) {
        this._clearInterrupt();
      }

      const worker = kernelWorkers.get(this);
      if (!worker) {
        sendReply({ success: false, message: 'Python worker is not available.' });
        return;
      }

      const id = ++this._debugReqId;
      const reply = await new Promise<PyodideDebugReply>(resolve => {
        this._pendingDebug.set(id, resolve);
        const envelope: PyodideDebugRequestEnvelope = {
          [PYODIDE_DEBUG_REQUEST_KEY]: { id, command, arguments: args },
        };
        try {
          worker.postMessage(envelope);
        } catch (err) {
          this._pendingDebug.delete(id);
          resolve({
            id,
            success: false,
            message: err instanceof Error ? err.message : String(err),
          });
        }
      });
      if (this.isDisposed) return;
      sendReply({
        success: reply.success,
        ...(reply.body !== undefined ? { body: reply.body } : {}),
        ...(reply.message !== undefined ? { message: reply.message } : {}),
      });
    } finally {
      sendStatus('idle');
    }
  }

  private _clearInterrupt(): void {
    if (this._interruptBuffer) {
      Atomics.store(this._interruptBuffer, 0, 0);
    }
  }

  private async _configurePackagePolicy(
    allowPackageInstalls: boolean,
    localPyodidePrefix: string,
    extra: PackagePolicyScriptOptions,
  ): Promise<void> {
    if (this.isDisposed) return;
    // Defense-in-depth: ensure the interrupt buffer is zero before running the
    // internal policy-setup snippet.
    this._clearInterrupt();
    const code = buildPackagePolicyScript(allowPackageInstalls, localPyodidePrefix, extra);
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
    initialDirectory?: string;
    params?: string;
    onWaitingForReady?: () => void;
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
