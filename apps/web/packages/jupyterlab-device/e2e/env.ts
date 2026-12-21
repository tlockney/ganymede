// Settings shared by the Playwright config, the global setup and the
// tests. Every one can be overridden from the environment.
import { tmpdir } from 'node:os';
import { join } from 'node:path';

export const GANYMEDE_BIN = process.env.GANYMEDE_BIN ?? 'ganymede';
export const TOKEN = process.env.E2E_TOKEN ?? 'e2e-token';
/** cdp-kernel's kernelspec for Node. */
export const KERNEL = process.env.E2E_KERNEL ?? 'cdp-node';
/** The server whose JupyterLab loads the extension. */
export const WITH_URL = `http://127.0.0.1:${Number(process.env.E2E_WITH_PORT ?? 18931)}`;
/** A server whose JupyterLab doesn't. */
export const WITHOUT_URL = `http://127.0.0.1:${Number(process.env.E2E_WITHOUT_PORT ?? 18932)}`;
/** The extension's name, as JupyterLab lists it. */
export const EXTENSION = '@tlockney/jupyterlab-ganymede-device';

/**
 * Everything a run writes: the notebooks' folder, the servers' data and
 * config dirs, and the copy of the built extension. Picked once by the
 * config and passed to the workers through the environment.
 */
export const WORK_DIR = (process.env.E2E_WORK_DIR ??= join(
  tmpdir(),
  `jupyterlab-device-e2e-${process.pid}`,
));
export const ROOT_DIR = join(WORK_DIR, 'root');
