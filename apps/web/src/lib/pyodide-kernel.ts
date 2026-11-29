import type { Contents } from '@jupyterlab/services';
import type { IKernel } from '@jupyterlite/services';
// Import the kernel module directly rather than the package barrel (`lib/index.js`),
// which re-exports `comlink.worker.js` and `coincident.worker.js` and would
// execute their top-level worker RPC handlers on `window` in dev/test builds.
import { PyodideKernel } from '@jupyterlite/pyodide-kernel/lib/kernel';
import assets from 'virtual:pyodide-assets';

export const PYODIDE_KERNEL_NAME = 'python';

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
  };
}

/**
 * JupyterLite's Pyodide kernel configured for this app's bundled assets (#291).
 */
export class GanymedePyodideKernel extends PyodideKernel {
  constructor(options: PyodideKernel.IOptions) {
    super(options);
    // PyodideKernel.dispose() rejects this._ready when disposed before Pyodide
    // finishes loading; attach a handler so cancelling or switching backends
    // mid-startup never raises an unhandled promise rejection.
    this.ready.catch(() => {});
  }

  protected override initRemoteOptions(options: PyodideKernel.IOptions) {
    const remote = super.initRemoteOptions(options);
    return {
      ...remote,
      // PyodideKernel appends _pypi's allJSONUrl unconditionally; deduplicate
      // when options.pipliteUrls already carries the same bundled index URL.
      pipliteUrls: [...new Set(remote.pipliteUrls)],
    };
  }
}

export function createPyodideKernel(
  options: IKernel.IOptions & {
    contentsManager: Contents.IManager;
    browsingContextId?: string;
    mountDrive: boolean;
  },
): GanymedePyodideKernel {
  const resolved = resolvePyodideAssets();
  return new GanymedePyodideKernel({
    ...options,
    pyodideUrl: resolved.pyodideUrl,
    pipliteWheelUrl: resolved.pipliteWheelUrl,
    pipliteUrls: [resolved.pipliteAllJsonUrl],
    disablePyPIFallback: false,
    loadPyodideOptions: {
      lockFileURL: resolved.lockFileUrl,
      packages: [],
    },
  });
}
