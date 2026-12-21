// Bundled Pyodide assets, lockfile trimmer, SHA-256 verification and cache (#291).
import { existsSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterEach, describe, expect, it, vi } from 'vitest';
import {
  buildPyodideCdnIndex,
  buildPyodidePlan,
  coincidentPatch,
  ensureCachedWheel,
  normalizePackageName,
  patchCoincidentBridge,
  patchCoincidentIndex,
  patchCoincidentWorker,
  pyodideAssets,
  sha256Hex,
  trimPyodideLock,
  verifySha256,
} from './pyodide-assets.ts';

const tmpDirs = [];
function makeTmpDir() {
  const dir = mkdtempSync(join(tmpdir(), 'pyodide-assets-test-'));
  tmpDirs.push(dir);
  return dir;
}

afterEach(() => {
  while (tmpDirs.length) rmSync(tmpDirs.pop(), { recursive: true, force: true });
});

const HASH_A = 'a'.repeat(64);
const HASH_B = 'b'.repeat(64);
const HASH_C = 'c'.repeat(64);
const HASH_D = 'd'.repeat(64);

function makeLock(packages) {
  return {
    info: { arch: 'wasm32', platform: 'emscripten_5_0_3', python: '3.14.2' },
    packages,
  };
}

describe('pyodide-assets', () => {
  it('normalizes PEP 503 package names', () => {
    expect(normalizePackageName('prompt_toolkit')).toBe('prompt-toolkit');
    expect(normalizePackageName('Foo.Bar__Baz')).toBe('foo-bar-baz');
  });

  it('trims pyodide-lock.json to transitive dependencies (normalizing names) plus extras', () => {
    const raw = makeLock({
      ipython: {
        name: 'ipython',
        version: '9.12.0',
        file_name: 'ipython-9.12.0-py3-none-any.whl',
        install_dir: 'site',
        sha256: HASH_A,
        imports: ['IPython'],
        depends: ['prompt_toolkit'],
      },
      'prompt-toolkit': {
        name: 'prompt_toolkit',
        version: '3.0.52',
        file_name: 'prompt_toolkit-3.0.52-py3-none-any.whl',
        install_dir: 'site',
        sha256: HASH_B,
        imports: ['prompt_toolkit'],
        depends: [],
      },
      scipy: {
        name: 'scipy',
        version: '1.17.0',
        file_name: 'scipy-1.17.0-wasm32.whl',
        install_dir: 'site',
        sha256: HASH_C,
        imports: ['scipy'],
        depends: [],
      },
    });
    const extras = [
      {
        key: 'comm',
        name: 'comm',
        version: '0.2.3',
        file_name: 'comm-0.2.3-py3-none-any.whl',
        url: 'https://files.pythonhosted.org/packages/comm-0.2.3-py3-none-any.whl',
        sha256: HASH_D,
        imports: ['comm'],
        depends: [],
      },
    ];

    const { lock, wheels } = trimPyodideLock(raw, '314.0.6', ['ipython'], extras);
    expect(Object.keys(lock.packages)).toEqual(['comm', 'ipython', 'prompt-toolkit']);
    expect(lock.packages.scipy).toBeUndefined();
    expect(wheels).toEqual([
      {
        key: 'comm',
        fileName: 'comm-0.2.3-py3-none-any.whl',
        url: 'https://files.pythonhosted.org/packages/comm-0.2.3-py3-none-any.whl',
        sha256: HASH_D,
      },
      {
        key: 'ipython',
        fileName: 'ipython-9.12.0-py3-none-any.whl',
        url: 'https://cdn.jsdelivr.net/pyodide/v314.0.6/full/ipython-9.12.0-py3-none-any.whl',
        sha256: HASH_A,
      },
      {
        key: 'prompt-toolkit',
        fileName: 'prompt_toolkit-3.0.52-py3-none-any.whl',
        url: 'https://cdn.jsdelivr.net/pyodide/v314.0.6/full/prompt_toolkit-3.0.52-py3-none-any.whl',
        sha256: HASH_B,
      },
    ]);
  });

  it('rejects missing dependencies, invalid digests, and path-traversal filenames', () => {
    expect(() => trimPyodideLock(makeLock({}), '314.0.6', ['missing'], [])).toThrow(
      /not found in pyodide-lock\.json/,
    );
    expect(() =>
      trimPyodideLock(
        makeLock({
          bad: {
            name: 'bad',
            version: '1.0',
            file_name: 'bad.whl',
            install_dir: 'site',
            sha256: 'not-a-hash',
            imports: [],
            depends: [],
          },
        }),
        '314.0.6',
        ['bad'],
        [],
      ),
    ).toThrow(/sha256/);
    expect(() =>
      trimPyodideLock(
        makeLock({
          evil: {
            name: 'evil',
            version: '1.0',
            file_name: '../evil.whl',
            install_dir: 'site',
            sha256: HASH_A,
            imports: [],
            depends: [],
          },
        }),
        '314.0.6',
        ['evil'],
        [],
      ),
    ).toThrow(/Unsafe Pyodide asset filename/);
  });

  it('builds a Pyodide CDN index for unbundled wheels only, excluding bundled, shared libs, and test zips', () => {
    const full = makeLock({
      numpy: {
        name: 'numpy',
        version: '2.4.6',
        file_name: 'numpy-2.4.6-cp314-cp314-pyemscripten_2026_0_wasm32.whl',
        install_dir: 'site',
        sha256: HASH_A,
        imports: ['numpy'],
        depends: [],
        package_type: 'package',
      },
      scikit_learn: {
        name: 'scikit-learn',
        version: '1.8.0',
        file_name: 'scikit_learn-1.8.0-cp314-cp314-pyemscripten_2026_0_wasm32.whl',
        install_dir: 'site',
        sha256: HASH_B.toUpperCase(),
        imports: ['sklearn'],
        depends: ['numpy'],
        package_type: 'package',
      },
      'scipy-tests': {
        name: 'scipy-tests',
        version: '1.18.0',
        file_name: 'scipy-tests.zip',
        install_dir: 'site',
        sha256: HASH_C,
        imports: [],
        depends: [],
        package_type: 'package',
      },
      libopenblas: {
        name: 'libopenblas',
        version: '0.3.31',
        file_name: 'libopenblas-0.3.31.zip',
        install_dir: 'dynlib',
        sha256: HASH_D,
        imports: [],
        depends: [],
        package_type: 'shared_library',
      },
    });
    const bundled = makeLock({ numpy: full.packages.numpy });

    const cdn = buildPyodideCdnIndex(full, bundled, '314.0.6');
    expect(Object.keys(cdn)).toEqual(['scikit-learn']);
    expect(cdn['scikit-learn']).toEqual({
      releases: {
        '1.8.0': [
          {
            digests: { sha256: HASH_B },
            filename: 'scikit_learn-1.8.0-cp314-cp314-pyemscripten_2026_0_wasm32.whl',
            url: 'https://cdn.jsdelivr.net/pyodide/v314.0.6/full/scikit_learn-1.8.0-cp314-cp314-pyemscripten_2026_0_wasm32.whl',
            yanked: false,
          },
        ],
      },
    });

    expect(() =>
      buildPyodideCdnIndex(
        makeLock({
          evil: {
            name: 'evil',
            version: '1.0',
            file_name: '../evil.whl',
            install_dir: 'site',
            sha256: HASH_A,
            imports: [],
            depends: [],
          },
        }),
        makeLock({}),
        '314.0.6',
      ),
    ).toThrow(/Unsafe Pyodide asset filename/);
  });

  it('verifies SHA-256 digests strictly', () => {
    const data = Buffer.from('wheel-bytes');
    const digest = sha256Hex(data);
    expect(() => verifySha256('pkg.whl', data, digest.toUpperCase())).not.toThrow();
    expect(() => verifySha256('pkg.whl', data, '0'.repeat(64))).toThrow(
      /SHA-256 mismatch for pkg\.whl/,
    );
  });

  it('caches verified wheels on disk and refuses mismatched downloads', async () => {
    const cacheDir = makeTmpDir();
    const payload = Buffer.from('verified-wheel-contents');
    const wheel = {
      key: 'demo',
      fileName: 'demo-1.0-py3-none-any.whl',
      url: 'https://cdn.example/demo-1.0-py3-none-any.whl',
      sha256: sha256Hex(payload),
    };

    // First fetch downloads, verifies, and writes cache.
    const fetcher = vi
      .fn()
      .mockImplementation(() => Promise.resolve(new Response(payload, { status: 200 })));
    const first = await ensureCachedWheel(wheel, cacheDir, fetcher);
    expect(first.equals(payload)).toBe(true);
    expect(fetcher).toHaveBeenCalledTimes(1);
    expect(readFileSync(join(cacheDir, wheel.fileName)).equals(payload)).toBe(true);

    // Repeat call hits local cache without calling fetch.
    const second = await ensureCachedWheel(wheel, cacheDir, fetcher);
    expect(second.equals(payload)).toBe(true);
    expect(fetcher).toHaveBeenCalledTimes(1);

    // Corrupted cache entry triggers re-download and repair.
    writeFileSync(join(cacheDir, wheel.fileName), Buffer.from('corrupted'));
    const repaired = await ensureCachedWheel(wheel, cacheDir, fetcher);
    expect(repaired.equals(payload)).toBe(true);
    expect(fetcher).toHaveBeenCalledTimes(2);

    // Tampered response fails hard, writes nothing to cache, and leaves no temp files.
    const badCache = makeTmpDir();
    const badFetch = vi
      .fn()
      .mockImplementation(() =>
        Promise.resolve(new Response(Buffer.from('tampered'), { status: 200 })),
      );
    await expect(ensureCachedWheel(wheel, badCache, badFetch)).rejects.toThrow(/SHA-256 mismatch/);
    expect(badFetch).toHaveBeenCalledTimes(1);
    expect(existsSync(join(badCache, wheel.fileName))).toBe(false);
    expect(readdirSync(badCache)).toEqual([]);

    // Pre-existing valid cached wheel is preserved and served without invoking a tampered fetcher.
    const preserved = await ensureCachedWheel(wheel, cacheDir, badFetch);
    expect(preserved.equals(payload)).toBe(true);
    expect(readFileSync(join(cacheDir, wheel.fileName)).equals(payload)).toBe(true);
    expect(badFetch).toHaveBeenCalledTimes(1);

    // Even when a cached entry is stale/corrupted, a tampered re-download never overwrites it.
    writeFileSync(join(cacheDir, wheel.fileName), Buffer.from('stale'));
    await expect(ensureCachedWheel(wheel, cacheDir, badFetch)).rejects.toThrow(/SHA-256 mismatch/);
    expect(readFileSync(join(cacheDir, wheel.fileName)).equals(Buffer.from('stale'))).toBe(true);
    expect(readdirSync(cacheDir)).toEqual([wheel.fileName]);
  });

  it('retries transient 5xx responses and fails immediately on 404', async () => {
    const cacheDir = makeTmpDir();
    const payload = Buffer.from('retry-ok');
    const wheel = {
      key: 'retry',
      fileName: 'retry-1.0.whl',
      url: 'https://cdn.example/retry-1.0.whl',
      sha256: sha256Hex(payload),
    };

    const flaky = vi
      .fn()
      .mockResolvedValueOnce(new Response('busy', { status: 503 }))
      .mockResolvedValueOnce(new Response(payload, { status: 200 }));
    const ok = await ensureCachedWheel(wheel, cacheDir, flaky);
    expect(ok.equals(payload)).toBe(true);
    expect(flaky).toHaveBeenCalledTimes(2);

    const missingCache = makeTmpDir();
    const notFound = vi.fn().mockResolvedValue(new Response('nope', { status: 404 }));
    await expect(ensureCachedWheel(wheel, missingCache, notFound)).rejects.toThrow(/HTTP 404/);
    expect(notFound).toHaveBeenCalledTimes(1);
  });

  it('builds a real plan from installed pyodide and pyodide-kernel packages', () => {
    const plan = buildPyodidePlan();
    expect(plan.pyodideVersion).toMatch(/^314\.0\./);
    expect(plan.kernelVersion).toMatch(/^0\.8\./);

    const corePaths = [...plan.coreDiskFiles.keys()];
    expect(corePaths).toContain(`${plan.pyodideSubdir}/pyodide.mjs`);
    expect(corePaths).toContain(`${plan.pyodideSubdir}/pyodide.asm.mjs`);
    expect(corePaths).toContain(`${plan.pyodideSubdir}/pyodide.asm.wasm`);
    expect(corePaths).toContain(`${plan.pyodideSubdir}/python_stdlib.zip`);

    const lock = JSON.parse(plan.lockJson);
    for (const expected of [
      'micropip',
      'jedi',
      'ipython',
      'prompt-toolkit',
      'matplotlib-inline',
      'numpy',
      'pandas',
      'matplotlib',
      'comm',
      'ipywidgets',
      'jupyterlab-widgets',
    ]) {
      expect(lock.packages[expected]).toBeDefined();
    }
    expect(lock.packages.scipy).toBeUndefined();
    expect(lock.packages['scikit-learn']).toBeUndefined();

    const cdnIndex = JSON.parse(plan.cdnIndexJson);
    expect(cdnIndex.scipy).toBeDefined();
    expect(cdnIndex['scikit-learn']).toBeDefined();
    expect(cdnIndex.numpy).toBeUndefined();
    expect(cdnIndex.pandas).toBeUndefined();
    expect(cdnIndex.matplotlib).toBeUndefined();
    expect(cdnIndex.scipy.releases[Object.keys(cdnIndex.scipy.releases)[0]][0].url).toBe(
      `https://cdn.jsdelivr.net/pyodide/v${plan.pyodideVersion}/full/${
        cdnIndex.scipy.releases[Object.keys(cdnIndex.scipy.releases)[0]][0].filename
      }`,
    );

    const pypiFiles = [...plan.pypiDiskFiles.keys()];
    expect(pypiFiles).toContain(`${plan.pypiSubdir}/all.json`);
    expect(pypiFiles.some(f => /\/piplite-.*\.whl$/.test(f))).toBe(true);
    expect(pypiFiles.some(f => /\/pyodide_kernel-.*\.whl$/.test(f))).toBe(true);
    expect(pypiFiles.some(f => /\/ipykernel-.*\.whl$/.test(f))).toBe(true);
    expect(pypiFiles.some(f => /\/widgetsnbextension-4\..*\.whl$/.test(f))).toBe(true);
  });

  it('emits nothing when unused (Quick Look) and exposes base-prefixed URLs when used', async () => {
    const plugin = pyodideAssets();
    plugin.configResolved({ base: '/app/' });

    const emitted = [];
    const ctx = { emitFile: f => emitted.push(f.fileName) };
    await plugin.generateBundle.call(ctx);
    expect(emitted).toEqual([]);

    const code = plugin.load(plugin.resolveId('virtual:pyodide-assets'));
    const urls = JSON.parse(code.replace(/^export default /, '').replace(/;$/, ''));
    expect(urls.pyodideUrl).toMatch(/^\/app\/pyodide\/pyodide-314\.0\.\d+\/pyodide\.mjs$/);
    expect(urls.lockFileUrl).toMatch(
      /^\/app\/pyodide\/pyodide-314\.0\.\d+\/pyodide-lock\.json\?v=[0-9a-f]{8}$/,
    );
    expect(urls.pipliteWheelUrl).toMatch(
      /^\/app\/pyodide\/pypi-0\.8\.\d+\/piplite-0\.8\.\d+-py3-none-any\.whl$/,
    );
    expect(urls.pipliteAllJsonUrl).toMatch(
      /^\/app\/pyodide\/pypi-0\.8\.\d+\/all\.json\?v=[0-9a-f]{8}$/,
    );
    expect(urls.pyodideCdnAllJsonUrl).toMatch(
      /^\/app\/pyodide\/pyodide-314\.0\.\d+\/cdn\/all\.json\?v=[0-9a-f]{8}$/,
    );

    const shimId = plugin.resolveId(
      './_pypi',
      '/repo/node_modules/@jupyterlite/pyodide-kernel/lib/kernel.js',
    );
    const shimCode = plugin.load(shimId);
    expect(shimCode).toContain('export const allJSONUrl');
    expect(shimCode).toContain('export const pipliteWheelUrl');
    expect(shimCode).toContain('/app/pyodide/pypi-');
  });

  it('serves allowlisted assets with expected MIME types and rejects traversal/malformed URLs in configureServer', () => {
    const plugin = pyodideAssets();
    plugin.configResolved({ base: '/app/' });
    const plan = buildPyodidePlan();

    let middleware;
    plugin.configureServer({
      middlewares: {
        use(fn) {
          middleware = fn;
        },
      },
    });
    expect(typeof middleware).toBe('function');

    const invoke = url => {
      const headers = new Map();
      let body;
      let nextCalled = false;
      let nextArg;
      const res = {
        setHeader(k, v) {
          headers.set(k.toLowerCase(), v);
        },
        end(data) {
          body = data;
        },
      };
      const next = err => {
        nextCalled = true;
        nextArg = err;
      };
      middleware({ url }, res, next);
      return { headers, body, nextCalled, nextArg };
    };

    const mjs = invoke(`/app/pyodide/${plan.pyodideSubdir}/pyodide.mjs`);
    expect(mjs.nextCalled).toBe(false);
    expect(mjs.headers.get('content-type')).toBe('text/javascript');
    expect(Buffer.isBuffer(mjs.body) && mjs.body.length > 0).toBe(true);

    const wasm = invoke(`/app/pyodide/${plan.pyodideSubdir}/pyodide.asm.wasm`);
    expect(wasm.nextCalled).toBe(false);
    expect(wasm.headers.get('content-type')).toBe('application/wasm');
    expect(Buffer.isBuffer(wasm.body) && wasm.body.length > 0).toBe(true);

    const lock = invoke(`/app/pyodide/${plan.pyodideSubdir}/pyodide-lock.json?v=12345678`);
    expect(lock.nextCalled).toBe(false);
    expect(lock.headers.get('content-type')).toBe('application/json');
    expect(lock.body).toBe(plan.lockJson);

    const cdnAllJson = invoke(`/app/pyodide/${plan.pyodideSubdir}/cdn/all.json?v=12345678`);
    expect(cdnAllJson.nextCalled).toBe(false);
    expect(cdnAllJson.headers.get('content-type')).toBe('application/json');
    expect(cdnAllJson.body).toBe(plan.cdnIndexJson);

    const allJson = invoke(`/app/pyodide/${plan.pypiSubdir}/all.json?v=deadbeef`);
    expect(allJson.nextCalled).toBe(false);
    expect(allJson.headers.get('content-type')).toBe('application/json');
    expect(JSON.parse(allJson.body.toString('utf8')).piplite).toBeDefined();

    const pipliteWhl = invoke(`/app/pyodide/${plan.pypiSubdir}/${plan.pipliteWheelFile}`);
    expect(pipliteWhl.nextCalled).toBe(false);
    expect(pipliteWhl.headers.get('content-type')).toBe('application/octet-stream');
    expect(Buffer.isBuffer(pipliteWhl.body) && pipliteWhl.body.length > 0).toBe(true);

    for (const badUrl of [
      '/app/pyodide/../../package.json',
      '/app/pyodide/%2e%2e/%2e%2e/package.json',
      `/app/pyodide/${plan.pyodideSubdir}/../package.json`,
      '/app/pyodide/%E0%A4%A',
      '/app/pyodide/does-not-exist.whl',
      '/assets/index.js',
    ]) {
      const result = invoke(badUrl);
      expect(result.nextCalled, badUrl).toBe(true);
      expect(result.nextArg, badUrl).toBeUndefined();
      expect(result.body, badUrl).toBeUndefined();
    }
  });

  it('patches coincident bridge, index, and worker for SharedArrayBuffer waitAsync and atomic publication (#295)', () => {
    const plugin = coincidentPatch();

    const bridgePath = join(process.cwd(), 'node_modules/coincident/esm/bridge.js');
    const bridgeOut = plugin.transform(readFileSync(bridgePath, 'utf8'), bridgePath);
    expect(bridgeOut?.code).toContain('Promise.resolve(res.value)');

    const indexPath = join(process.cwd(), 'node_modules/coincident/esm/index.js');
    const indexOut = plugin.transform(readFileSync(indexPath, 'utf8'), indexPath);
    expect(indexOut?.code).toContain('Atomics.store(sb, 0, firstWord)');

    const workerPath = join(
      process.cwd(),
      'node_modules/@jupyterlite/pyodide-kernel/lib/coincident.worker.js',
    );
    const workerOut = plugin.transform(readFileSync(workerPath, 'utf8'), workerPath);
    expect(workerOut?.code).toContain('Atomics.store(S,0,V)');

    expect(plugin.transform('export const x = 1;', '/tmp/other.js')).toBeUndefined();
    expect(() => patchCoincidentBridge('const x = 1;')).toThrow(/Unexpected coincident/);
    expect(() => patchCoincidentIndex('const x = 1;')).toThrow(/Unexpected coincident/);
    expect(() => patchCoincidentWorker('const x = 1;')).toThrow(/Unexpected coincident/);
  });
});
