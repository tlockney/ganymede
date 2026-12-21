// Pyodide core runtime, bundled Python wheels (numpy, pandas, matplotlib,
// ipywidgets, and the kernel's own startup dependencies) and
// @jupyterlite/pyodide-kernel's local wheel index (#291).
//
// `virtual:pyodide-assets` exports the URLs the Pyodide kernel loads from this
// app's origin so no request goes to jsDelivr or PyPI during startup or when
// importing bundled packages. The plugin also intercepts
// `@jupyterlite/pyodide-kernel/lib/_pypi` so Vite and Vitest don't try to
// import `.whl` files as JS or parse `all.json` as an object instead of a URL.
//
// The build emits all files under `pyodide/` (excluded from Workbox's precache
// and cached on first use in `vite.config.ts`), only when a target imports the
// kernel or `virtual:pyodide-assets` (so Quick Look and Runner emit nothing).
// Wheels from Pyodide's lockfile and the pinned pure-Python wheels are verified
// against their SHA-256 digests and cached locally between builds.

import { createHash, randomBytes } from 'node:crypto';
import {
  existsSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  renameSync,
  rmSync,
  writeFileSync,
} from 'node:fs';
import { join } from 'node:path';
import type { Plugin } from 'vite';

const VIRTUAL = 'virtual:pyodide-assets';
const RESOLVED = '\0' + VIRTUAL;
const PYPI_SHIM = '\0ganymede-pyodide-pypi';
export const DIR = 'pyodide';

/** Core files Pyodide 314 loads from `indexURL` (`node_modules/pyodide/`). */
export const CORE_FILES = [
  'pyodide.mjs',
  'pyodide.asm.mjs',
  'pyodide.asm.wasm',
  'python_stdlib.zip',
] as const;

/**
 * Packages from `node_modules/pyodide/pyodide-lock.json` bundled into the app
 * (plus all transitive dependencies): kernel startup (`micropip`, `jedi`,
 * `ipython`) and the decided scientific stack (`numpy`, `pandas`, `matplotlib`).
 */
export const DEFAULT_LOCK_PACKAGES = [
  'micropip',
  'jedi',
  'ipython',
  'numpy',
  'pandas',
  'matplotlib',
] as const;

export interface PyodideLockPackage {
  name: string;
  version: string;
  file_name: string;
  install_dir: string;
  sha256: string;
  imports: string[];
  depends: string[];
  package_type?: string;
  unvendored_tests?: boolean;
}

export interface PyodideLock {
  info: Record<string, unknown>;
  packages: Record<string, PyodideLockPackage>;
}

export interface PyodideCdnArtifact {
  digests: { sha256: string };
  filename: string;
  url: string;
  yanked: false;
}

export interface PyodideCdnIndexEntry {
  releases: Record<string, PyodideCdnArtifact[]>;
}

export type PyodideCdnIndex = Record<string, PyodideCdnIndexEntry>;

export interface ExtraWheelSpec {
  /** Normalized package key in `pyodide-lock.json`. */
  key: string;
  name: string;
  version: string;
  file_name: string;
  url: string;
  sha256: string;
  imports: string[];
  depends: string[];
}

export interface WheelDownload {
  key: string;
  fileName: string;
  url: string;
  sha256: string;
}

/**
 * Pure-Python wheels absent from Pyodide 314.0.6's lockfile that are required
 * offline:
 * - `comm` (BSD-3-Clause): required at kernel startup by `@jupyterlite/pyodide-kernel`.
 * - `ipywidgets` and `jupyterlab-widgets` (BSD-3-Clause): match the app's
 *   `@jupyter-widgets/base` 6.x / `controls` 5.x (protocol 2.1.0, widgets 2.0.0)
 *   and pair with pyodide-kernel's `widgetsnbextension` 4.0.999 stub.
 */
export const EXTRA_WHEELS: readonly ExtraWheelSpec[] = [
  {
    key: 'comm',
    name: 'comm',
    version: '0.2.3',
    file_name: 'comm-0.2.3-py3-none-any.whl',
    url: 'https://files.pythonhosted.org/packages/60/97/891a0971e1e4a8c5d2b20bbe0e524dc04548d2307fee33cdeba148fd4fc7/comm-0.2.3-py3-none-any.whl',
    sha256: 'c615d91d75f7f04f095b30d1c1711babd43bdc6419c1be9886a85f2f4e489417',
    imports: ['comm'],
    depends: [],
  },
  {
    key: 'jupyterlab-widgets',
    name: 'jupyterlab_widgets',
    version: '3.0.17',
    file_name: 'jupyterlab_widgets-3.0.17-py3-none-any.whl',
    url: 'https://files.pythonhosted.org/packages/33/ef/6d27fc118f58cb24886da413545a7efb0853d405fddbfd8b2d9ac09fbed4/jupyterlab_widgets-3.0.17-py3-none-any.whl',
    sha256: '40ac1e9955acf116c4d995d9bfa082d86ad9ec6d91c4f134827cf5e0a5eb75e0',
    imports: ['jupyterlab_widgets'],
    depends: [],
  },
  {
    key: 'ipywidgets',
    name: 'ipywidgets',
    version: '8.1.9',
    file_name: 'ipywidgets-8.1.9-py3-none-any.whl',
    url: 'https://files.pythonhosted.org/packages/c3/55/298e9b3b864a198234997e87a1471c1b17d7f3546ace6d18fb5cf1ce24b2/ipywidgets-8.1.9-py3-none-any.whl',
    sha256: 'f2b8cbcaae10252b809fbe4d7470db75c09b769a32cbf816d20e5ca6d3c5a79d',
    imports: ['ipywidgets'],
    depends: ['comm', 'ipython', 'traitlets', 'jupyterlab-widgets'],
  },
];

const SHA256_RE = /^[0-9a-f]{64}$/i;
const DOWNLOAD_CONCURRENCY = 6;
const DOWNLOAD_ATTEMPTS = 3;

const modulesDir = () => join(process.cwd(), 'node_modules');
const pyodidePkgDir = () => join(modulesDir(), 'pyodide');
const kernelPkgDir = () => join(modulesDir(), '@jupyterlite', 'pyodide-kernel');

function packageVersion(pkgPath: string): string {
  return (JSON.parse(readFileSync(join(pkgPath, 'package.json'), 'utf8')) as { version: string })
    .version;
}

/** PEP 503 package name normalization (`prompt_toolkit` -> `prompt-toolkit`). */
export function normalizePackageName(name: string): string {
  return name.toLowerCase().replace(/[-_.]+/g, '-');
}

export function sha256Hex(data: Uint8Array): string {
  return createHash('sha256').update(data).digest('hex');
}

function assertSafeFileName(fileName: string): void {
  if (
    !fileName ||
    fileName.includes('/') ||
    fileName.includes('\\') ||
    fileName.includes('\0') ||
    fileName === '.' ||
    fileName === '..' ||
    fileName.includes('..')
  ) {
    throw new Error(`Unsafe Pyodide asset filename: ${JSON.stringify(fileName)}`);
  }
}

export function verifySha256(fileName: string, data: Uint8Array, expected: string): void {
  if (!SHA256_RE.test(expected)) {
    throw new Error(`Invalid expected SHA-256 for ${fileName}: ${JSON.stringify(expected)}`);
  }
  const actual = sha256Hex(data);
  if (actual !== expected.toLowerCase()) {
    throw new Error(
      `SHA-256 mismatch for ${fileName}: expected ${expected.toLowerCase()}, got ${actual}`,
    );
  }
}

/**
 * Resolves `roots` and `extras` with all transitive `depends` against `lock`
 * (normalizing PEP 503 names), producing a trimmed lockfile listing only the
 * bundled packages and the verified wheel download manifest.
 */
export function trimPyodideLock(
  lock: PyodideLock,
  pyodideVersion: string,
  roots: readonly string[] = DEFAULT_LOCK_PACKAGES,
  extras: readonly ExtraWheelSpec[] = EXTRA_WHEELS,
): { lock: PyodideLock; wheels: WheelDownload[] } {
  const lockByNorm = new Map<string, [string, PyodideLockPackage]>();
  for (const [key, pkg] of Object.entries(lock.packages)) {
    lockByNorm.set(normalizePackageName(key), [key, pkg]);
  }
  const extraByNorm = new Map<string, ExtraWheelSpec>();
  for (const extra of extras) {
    extraByNorm.set(normalizePackageName(extra.key), extra);
  }

  const packages = new Map<string, PyodideLockPackage>();
  const wheels = new Map<string, WheelDownload>();
  const seen = new Set<string>();
  const queue: string[] = [...roots, ...extras.map(e => e.key)];

  while (queue.length > 0) {
    const raw = queue.shift()!;
    const norm = normalizePackageName(raw);
    if (seen.has(norm)) continue;
    seen.add(norm);

    const lockEntry = lockByNorm.get(norm);
    if (lockEntry) {
      const [key, pkg] = lockEntry;
      assertSafeFileName(pkg.file_name);
      if (!SHA256_RE.test(pkg.sha256)) {
        throw new Error(`Missing or invalid sha256 for lockfile package ${key}`);
      }
      packages.set(key, pkg);
      wheels.set(key, {
        key,
        fileName: pkg.file_name,
        url: `https://cdn.jsdelivr.net/pyodide/v${pyodideVersion}/full/${pkg.file_name}`,
        sha256: pkg.sha256.toLowerCase(),
      });
      for (const dep of pkg.depends ?? []) queue.push(dep);
      continue;
    }

    const extra = extraByNorm.get(norm);
    if (extra) {
      assertSafeFileName(extra.file_name);
      if (!SHA256_RE.test(extra.sha256)) {
        throw new Error(`Missing or invalid sha256 for extra wheel ${extra.key}`);
      }
      packages.set(extra.key, {
        name: extra.name,
        version: extra.version,
        file_name: extra.file_name,
        install_dir: 'site',
        sha256: extra.sha256.toLowerCase(),
        imports: [...extra.imports],
        depends: [...extra.depends],
        package_type: 'package',
        unvendored_tests: false,
      });
      wheels.set(extra.key, {
        key: extra.key,
        fileName: extra.file_name,
        url: extra.url,
        sha256: extra.sha256.toLowerCase(),
      });
      for (const dep of extra.depends) queue.push(dep);
      continue;
    }

    throw new Error(`Package "${raw}" not found in pyodide-lock.json`);
  }

  const sortedPackages: Record<string, PyodideLockPackage> = {};
  for (const key of [...packages.keys()].sort()) {
    sortedPackages[key] = packages.get(key)!;
  }

  const sortedWheels = [...wheels.values()].sort((a, b) => a.key.localeCompare(b.key));
  return {
    lock: { info: lock.info, packages: sortedPackages },
    wheels: sortedWheels,
  };
}

/**
 * Builds a Warehouse-like `all.json` package index for every unbundled `.whl`
 * package in `fullLock` pointing to the matching Pyodide CDN version
 * (`https://cdn.jsdelivr.net/pyodide/v<version>/full/<file_name>`) with pinned
 * SHA-256 digests (#294). Bundled packages stay out of this index so they
 * always load from the app itself; shared libraries and test zips are excluded.
 */
export function buildPyodideCdnIndex(
  fullLock: PyodideLock,
  bundledLock: PyodideLock,
  pyodideVersion: string,
): PyodideCdnIndex {
  const bundled = new Set(Object.keys(bundledLock.packages).map(normalizePackageName));
  const entries = new Map<string, PyodideCdnIndexEntry>();

  for (const [key, pkg] of Object.entries(fullLock.packages)) {
    const norm = normalizePackageName(key);
    if (bundled.has(norm)) continue;
    if ((pkg.package_type ?? 'package') !== 'package') continue;
    if (!pkg.file_name.endsWith('.whl')) continue;
    assertSafeFileName(pkg.file_name);
    if (!SHA256_RE.test(pkg.sha256)) {
      throw new Error(`Missing or invalid sha256 for lockfile package ${key}`);
    }
    entries.set(norm, {
      releases: {
        [pkg.version]: [
          {
            digests: { sha256: pkg.sha256.toLowerCase() },
            filename: pkg.file_name,
            url: `https://cdn.jsdelivr.net/pyodide/v${pyodideVersion}/full/${pkg.file_name}`,
            yanked: false,
          },
        ],
      },
    });
  }

  const sorted: PyodideCdnIndex = {};
  for (const key of [...entries.keys()].sort()) {
    sorted[key] = entries.get(key)!;
  }
  return sorted;
}

export function pyodideCacheDir(pyodideVersion: string): string {
  const root = process.env.PYODIDE_CACHE_DIR
    ? process.env.PYODIDE_CACHE_DIR
    : join(process.cwd(), 'node_modules', '.cache', 'ganymede-pyodide');
  return join(root, pyodideVersion);
}

/**
 * Returns the verified wheel bytes, reading from `cacheDir` when present and
 * valid, or downloading from `wheel.url`, verifying SHA-256, and writing
 * atomically into `cacheDir`.
 */
export async function ensureCachedWheel(
  wheel: WheelDownload,
  cacheDir: string,
  fetcher: typeof fetch = globalThis.fetch,
): Promise<Buffer> {
  assertSafeFileName(wheel.fileName);
  const dest = join(cacheDir, wheel.fileName);
  if (existsSync(dest)) {
    const cached = readFileSync(dest);
    if (sha256Hex(cached) === wheel.sha256.toLowerCase()) {
      return cached;
    }
  }

  let lastError: unknown;
  for (let attempt = 1; attempt <= DOWNLOAD_ATTEMPTS; attempt++) {
    try {
      const res = await fetcher(wheel.url);
      if (!res.ok) {
        const err = new Error(`Failed to fetch ${wheel.url}: HTTP ${res.status}`);
        // Don't retry permanent client errors (other than rate limits).
        if (res.status >= 400 && res.status < 500 && res.status !== 429) {
          throw err;
        }
        lastError = err;
      } else {
        const buf = Buffer.from(await res.arrayBuffer());
        verifySha256(wheel.fileName, buf, wheel.sha256);
        mkdirSync(cacheDir, { recursive: true });
        const tmp = `${dest}.${process.pid}.${randomBytes(6).toString('hex')}.tmp`;
        try {
          writeFileSync(tmp, buf);
          renameSync(tmp, dest);
        } catch (writeErr) {
          rmSync(tmp, { force: true });
          throw writeErr;
        }
        return buf;
      }
    } catch (err) {
      if (err instanceof Error && err.message.startsWith('SHA-256 mismatch')) {
        throw err;
      }
      if (err instanceof Error && /HTTP 4(?!29)\d\d/.test(err.message)) {
        throw err;
      }
      lastError = err;
    }
    if (attempt < DOWNLOAD_ATTEMPTS) {
      await new Promise(resolve => setTimeout(resolve, attempt * 300));
    }
  }
  throw lastError instanceof Error
    ? lastError
    : new Error(`Failed to fetch ${wheel.url}: ${String(lastError)}`);
}

async function mapWithConcurrency<T, R>(
  items: readonly T[],
  limit: number,
  fn: (item: T) => Promise<R>,
): Promise<R[]> {
  const results = new Array<R>(items.length);
  let next = 0;
  const worker = async () => {
    while (next < items.length) {
      const index = next++;
      results[index] = await fn(items[index]!);
    }
  };
  await Promise.all(Array.from({ length: Math.min(limit, items.length) }, worker));
  return results;
}

function contentTypeFor(name: string): string {
  if (name.endsWith('.mjs') || name.endsWith('.js')) return 'text/javascript';
  if (name.endsWith('.wasm')) return 'application/wasm';
  if (name.endsWith('.json')) return 'application/json';
  if (name.endsWith('.zip')) return 'application/zip';
  return 'application/octet-stream';
}

interface PyodidePlan {
  pyodideVersion: string;
  kernelVersion: string;
  pyodideSubdir: string;
  pypiSubdir: string;
  lockJson: string;
  lockHash: string;
  cdnIndexJson: string;
  cdnIndexHash: string;
  allJsonHash: string;
  pipliteWheelFile: string;
  coreDiskFiles: Map<string, string>;
  pypiDiskFiles: Map<string, string>;
  wheelsByPath: Map<string, WheelDownload>;
  wheels: WheelDownload[];
  pypiExports: Array<{ exportName: string; fileName: string }>;
}

/**
 * Reads `node_modules/pyodide/` and `node_modules/@jupyterlite/pyodide-kernel/`
 * on disk (no network) to build the exact file plan and trimmed lockfile.
 */
export function buildPyodidePlan(): PyodidePlan {
  const pyodideDir = pyodidePkgDir();
  const kernelDir = kernelPkgDir();
  const pyodideVersion = packageVersion(pyodideDir);
  const kernelVersion = packageVersion(kernelDir);
  const pyodideSubdir = `pyodide-${pyodideVersion}`;
  const pypiSubdir = `pypi-${kernelVersion}`;

  const rawLock = JSON.parse(
    readFileSync(join(pyodideDir, 'pyodide-lock.json'), 'utf8'),
  ) as PyodideLock;
  const { lock, wheels } = trimPyodideLock(rawLock, pyodideVersion);
  const lockJson = JSON.stringify(lock);
  const lockHash = sha256Hex(Buffer.from(lockJson)).slice(0, 8);
  const cdnIndexJson = JSON.stringify(buildPyodideCdnIndex(rawLock, lock, pyodideVersion));
  const cdnIndexHash = sha256Hex(Buffer.from(cdnIndexJson)).slice(0, 8);

  const coreDiskFiles = new Map<string, string>();
  for (const file of CORE_FILES) {
    const disk = join(pyodideDir, file);
    if (!existsSync(disk)) throw new Error(`Missing Pyodide core file: ${disk}`);
    coreDiskFiles.set(`${pyodideSubdir}/${file}`, disk);
  }

  const pypiDir = join(kernelDir, 'pypi');
  const pypiDiskFiles = new Map<string, string>();
  let pipliteWheelFile = '';
  for (const file of readdirSync(pypiDir).sort()) {
    if (!file.endsWith('.whl') && file !== 'all.json') continue;
    pypiDiskFiles.set(`${pypiSubdir}/${file}`, join(pypiDir, file));
    if (file.startsWith('piplite-') && file.endsWith('.whl')) {
      pipliteWheelFile = file;
    }
  }
  if (!pipliteWheelFile) {
    throw new Error(`Could not find piplite wheel in ${pypiDir}`);
  }
  const allJsonBytes = readFileSync(join(pypiDir, 'all.json'));
  const allJsonHash = sha256Hex(allJsonBytes).slice(0, 8);

  const wheelsByPath = new Map<string, WheelDownload>();
  for (const wheel of wheels) {
    wheelsByPath.set(`${pyodideSubdir}/${wheel.fileName}`, wheel);
  }

  const pypiJs = readFileSync(join(kernelDir, 'lib', '_pypi.js'), 'utf8');
  const pypiExports: Array<{ exportName: string; fileName: string }> = [];
  for (const m of pypiJs.matchAll(
    /export\s+\*\s+as\s+(\w+)\s+from\s+['"]\.\.\/pypi\/([^'"]+)['"]/g,
  )) {
    pypiExports.push({ exportName: m[1]!, fileName: m[2]! });
  }
  if (pypiExports.length === 0) {
    throw new Error('Could not parse exports from @jupyterlite/pyodide-kernel/lib/_pypi.js');
  }

  return {
    pyodideVersion,
    kernelVersion,
    pyodideSubdir,
    pypiSubdir,
    lockJson,
    lockHash,
    cdnIndexJson,
    cdnIndexHash,
    allJsonHash,
    pipliteWheelFile,
    coreDiskFiles,
    pypiDiskFiles,
    wheelsByPath,
    wheels,
    pypiExports,
  };
}

const COINCIDENT_BRIDGE_RE = /\/node_modules\/coincident\/esm\/bridge\.js(?:\?.*)?$/;
const COINCIDENT_INDEX_RE = /\/node_modules\/coincident\/esm\/index\.js(?:\?.*)?$/;
const COINCIDENT_WORKER_RE =
  /\/node_modules\/@jupyterlite\/pyodide-kernel\/lib\/coincident\.worker\.js(?:\?.*)?$/;

const COINCIDENT_ATOMICS_LINE = 'let {notify, wait, waitAsync} = Atomics;';
const COINCIDENT_INDEX_PHASE2 = `                // unlock the wait lock later on
                sb[0] = 1;
              }
              // no action means: get results out of the well known \`id\`
              // wait lock automatically unlocked here as no \`0\` value would
              // possibly ever land at index \`0\`
              else {
                const result = results.get(id);
                results.delete(id);
                // populate the SharedArrayBuffer with utf-16 chars code
                for (let ui16a = new Uint16Array(sb.buffer), i = 0; i < result.length; i++)
                  ui16a[i] = result.charCodeAt(i);
              }`;
const COINCIDENT_WORKER_PHASE2 =
  'S[0]=1}else{let W=O.get(b);O.delete(b);for(let J=new Pe(S.buffer),d=0;d<W.length;d++)J[d]=W.charCodeAt(d)}';

/**
 * Patches `coincident@1.2.3`'s `bridge.js` so `waitAsync` always returns a
 * `{ async: true, value: Promise }` object even when the Worker publishes the
 * result before the main thread enters `Atomics.waitAsync` (which otherwise
 * returns `{ async: false, value: 'not-equal' }` and crashes
 * `coincident`'s `waitFor(...).value.then(...)`, #295).
 */
export function patchCoincidentBridge(code: string): string {
  if (!code.includes(COINCIDENT_ATOMICS_LINE)) {
    throw new Error('Unexpected coincident/esm/bridge.js format: Atomics destructuring not found');
  }
  return code.replace(
    COINCIDENT_ATOMICS_LINE,
    `${COINCIDENT_ATOMICS_LINE}
if (waitAsync) {
  const _nativeWaitAsync = waitAsync;
  waitAsync = (buffer, index, value, timeout) => {
    const res = _nativeWaitAsync(buffer, index, value, timeout);
    return res.async ? res : { async: true, value: Promise.resolve(res.value) };
  };
}`,
  );
}

/**
 * Patches `coincident@1.2.3`'s main-thread `index.js` writer so phase 2 writes
 * UTF-16 characters past `sb[0]` first and publishes `sb[0]` last with
 * `Atomics.store` (release semantics), preventing a concurrent Worker
 * `Atomics.wait(sb, 0, 0)` from waking mid-loop and reading zeroed tail bytes.
 */
export function patchCoincidentIndex(code: string): string {
  if (!code.includes(COINCIDENT_INDEX_PHASE2)) {
    throw new Error('Unexpected coincident/esm/index.js format: phase-2 writer not found');
  }
  return code.replace(
    COINCIDENT_INDEX_PHASE2,
    `                // unlock the wait lock later on with release semantics
                if (typeof SharedArrayBuffer === 'function' && sb.buffer instanceof SharedArrayBuffer) {
                  Atomics.store(sb, 0, 1);
                } else {
                  sb[0] = 1;
                }
              }
              else {
                const result = results.get(id);
                results.delete(id);
                // Write chars past sb[0] first, then publish sb[0] atomically
                // so a concurrent Atomics.wait/waitAsync cannot observe torn zeros.
                const ui16a = new Uint16Array(sb.buffer);
                for (let i = 2; i < result.length; i++) ui16a[i] = result.charCodeAt(i);
                const head = new Uint16Array(2);
                if (result.length > 0) head[0] = result.charCodeAt(0);
                if (result.length > 1) head[1] = result.charCodeAt(1);
                const firstWord = new Int32Array(head.buffer)[0];
                if (typeof SharedArrayBuffer === 'function' && sb.buffer instanceof SharedArrayBuffer) {
                  Atomics.store(sb, 0, firstWord);
                } else {
                  sb[0] = firstWord;
                }
              }`,
  );
}

/**
 * Patches `@jupyterlite/pyodide-kernel`'s bundled `coincident.worker.js`
 * writer with the same write-tail-first + atomic-publish fix so large Python
 * replies (e.g. tracebacks) cannot be read mid-copy by the main thread's
 * `Atomics.waitAsync` (#295).
 */
export function patchCoincidentWorker(code: string): string {
  if (!code.includes(COINCIDENT_WORKER_PHASE2)) {
    throw new Error('Unexpected coincident.worker.js format: phase-2 writer not found');
  }
  return code.replace(
    COINCIDENT_WORKER_PHASE2,
    'if(typeof SharedArrayBuffer==="function"&&S.buffer instanceof SharedArrayBuffer)Atomics.store(S,0,1);else S[0]=1}else{let W=O.get(b);O.delete(b);let J=new Pe(S.buffer);for(let d=2;d<W.length;d++)J[d]=W.charCodeAt(d);let H=new Pe(2);if(W.length>0)H[0]=W.charCodeAt(0);if(W.length>1)H[1]=W.charCodeAt(1);let V=new ve(H.buffer)[0];if(typeof SharedArrayBuffer==="function"&&S.buffer instanceof SharedArrayBuffer)Atomics.store(S,0,V);else S[0]=V}',
  );
}

/**
 * Vite plugin fixing `coincident@1.2.3`'s two SharedArrayBuffer races in both
 * the main bundle and the bundled module worker (`worker.plugins`).
 */
export function coincidentPatch(): Plugin {
  return {
    name: 'ganymede-coincident-patch',
    enforce: 'pre',
    transform(code, id) {
      const normalized = id.replace(/\\/g, '/');
      if (COINCIDENT_BRIDGE_RE.test(normalized)) {
        return { code: patchCoincidentBridge(code), map: null };
      }
      if (COINCIDENT_INDEX_RE.test(normalized)) {
        return { code: patchCoincidentIndex(code), map: null };
      }
      if (COINCIDENT_WORKER_RE.test(normalized)) {
        return { code: patchCoincidentWorker(code), map: null };
      }
      return undefined;
    },
  };
}

export function pyodideAssets(): Plugin {
  let base = '/';
  let used = false;
  let cachedPlan: PyodidePlan | undefined;
  const inflight = new Map<string, Promise<Buffer>>();
  const plan = () => (cachedPlan ??= buildPyodidePlan());

  const loadWheel = (wheel: WheelDownload): Promise<Buffer> => {
    let pending = inflight.get(wheel.fileName);
    if (!pending) {
      pending = ensureCachedWheel(wheel, pyodideCacheDir(plan().pyodideVersion)).catch(err => {
        inflight.delete(wheel.fileName);
        throw err;
      });
      inflight.set(wheel.fileName, pending);
    }
    return pending;
  };

  return {
    name: 'ganymede-pyodide-assets',
    enforce: 'pre',
    configResolved(config) {
      base = config.base;
    },
    resolveId(source, importer) {
      if (source === VIRTUAL) return RESOLVED;
      if (
        (source === './_pypi' || source === './_pypi.js') &&
        importer?.replace(/\\/g, '/').includes('/node_modules/@jupyterlite/pyodide-kernel/')
      ) {
        return PYPI_SHIM;
      }
      if (
        source
          .replace(/\\/g, '/')
          .endsWith('/node_modules/@jupyterlite/pyodide-kernel/lib/_pypi.js')
      ) {
        return PYPI_SHIM;
      }
      return undefined;
    },
    load(id) {
      if (id === RESOLVED) {
        used = true;
        const p = plan();
        const at = (rel: string) => `${base}${DIR}/${rel}`;
        const urls = {
          pyodideUrl: at(`${p.pyodideSubdir}/pyodide.mjs`),
          lockFileUrl: at(`${p.pyodideSubdir}/pyodide-lock.json?v=${p.lockHash}`),
          pipliteWheelUrl: at(`${p.pypiSubdir}/${p.pipliteWheelFile}`),
          pipliteAllJsonUrl: at(`${p.pypiSubdir}/all.json?v=${p.allJsonHash}`),
          pyodideCdnAllJsonUrl: at(`${p.pyodideSubdir}/cdn/all.json?v=${p.cdnIndexHash}`),
        };
        return `export default ${JSON.stringify(urls)};`;
      }
      if (id === PYPI_SHIM) {
        used = true;
        const p = plan();
        const lines = [
          'const resolveUrl = path => (typeof location !== "undefined" ? new URL(path, location.href).href : path);',
        ];
        for (const { exportName, fileName } of p.pypiExports) {
          const query = fileName === 'all.json' ? `?v=${p.allJsonHash}` : '';
          const rel = `${base}${DIR}/${p.pypiSubdir}/${fileName}${query}`;
          lines.push(
            `export const ${exportName} = { get default() { return resolveUrl(${JSON.stringify(rel)}); } };`,
          );
        }
        return lines.join('\n');
      }
      return undefined;
    },
    configureServer(server) {
      server.middlewares.use((req, res, next) => {
        const rawPath = (req.url ?? '').split('?')[0] ?? '';
        let path: string;
        try {
          path = decodeURIComponent(rawPath);
        } catch {
          return next();
        }
        const prefix = `${base}${DIR}/`;
        if (!path.startsWith(prefix)) return next();
        const rel = path.slice(prefix.length);
        const p = plan();

        if (rel === `${p.pyodideSubdir}/pyodide-lock.json`) {
          res.setHeader('Content-Type', 'application/json');
          res.end(p.lockJson);
          return;
        }
        if (rel === `${p.pyodideSubdir}/cdn/all.json`) {
          res.setHeader('Content-Type', 'application/json');
          res.end(p.cdnIndexJson);
          return;
        }
        const disk = p.coreDiskFiles.get(rel) ?? p.pypiDiskFiles.get(rel);
        if (disk) {
          res.setHeader('Content-Type', contentTypeFor(rel));
          res.end(readFileSync(disk));
          return;
        }
        const wheel = p.wheelsByPath.get(rel);
        if (wheel) {
          loadWheel(wheel).then(
            buf => {
              res.setHeader('Content-Type', contentTypeFor(rel));
              res.end(buf);
            },
            err => next(err),
          );
          return;
        }
        next();
      });
    },
    async generateBundle() {
      // Only builds whose pages import Pyodide assets (not Quick Look or Runner).
      if (!used) return;
      const p = plan();
      for (const [rel, disk] of p.coreDiskFiles) {
        this.emitFile({ type: 'asset', fileName: `${DIR}/${rel}`, source: readFileSync(disk) });
      }
      this.emitFile({
        type: 'asset',
        fileName: `${DIR}/${p.pyodideSubdir}/pyodide-lock.json`,
        source: p.lockJson,
      });
      this.emitFile({
        type: 'asset',
        fileName: `${DIR}/${p.pyodideSubdir}/cdn/all.json`,
        source: p.cdnIndexJson,
      });
      for (const [rel, disk] of p.pypiDiskFiles) {
        this.emitFile({ type: 'asset', fileName: `${DIR}/${rel}`, source: readFileSync(disk) });
      }
      const fetched = await mapWithConcurrency(p.wheels, DOWNLOAD_CONCURRENCY, async wheel => ({
        wheel,
        data: await loadWheel(wheel),
      }));
      for (const { wheel, data } of fetched) {
        this.emitFile({
          type: 'asset',
          fileName: `${DIR}/${p.pyodideSubdir}/${wheel.fileName}`,
          source: data,
        });
      }
    },
  };
}
