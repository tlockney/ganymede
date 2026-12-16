// Starts two `ganymede serve`s on one fresh folder: one whose JupyterLab
// loads the built extension (--labextensions-path), one whose doesn't.
// Each gets its own empty Ganymede data dir and config dirs, so nothing
// from the developer's own setup (installed extensions, ganymede.toml,
// JupyterLab workspaces) is read. JupyterLab itself is the newest one
// `ganymede lab install` put in the developer's data dir.
import { type ChildProcess, execFileSync, spawn } from 'node:child_process';
import { cpSync, existsSync, mkdirSync, readFileSync, rmSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  EXTENSION,
  GANYMEDE_BIN,
  KERNEL,
  ROOT_DIR,
  TOKEN,
  WITH_URL,
  WITHOUT_URL,
  WORK_DIR,
} from './env.ts';

const BUILT = join(dirname(fileURLToPath(import.meta.url)), '..', 'labextension');

/** The static dir of the newest JupyterLab `ganymede lab install` installed. */
function labStatic(): string {
  if (process.env.E2E_LAB_STATIC_DIR) return process.env.E2E_LAB_STATIC_DIR;
  const info = JSON.parse(execFileSync(GANYMEDE_BIN, ['info', '--json'], { encoding: 'utf8' }));
  const versions: string[] = info.lab_versions ?? [];
  if (!info.lab_dir || versions.length === 0) {
    throw new Error(`no JupyterLab installed: run \`${GANYMEDE_BIN} lab install\``);
  }
  return join(info.lab_dir, versions[versions.length - 1], 'static');
}

async function waitForServer(child: ChildProcess, url: string, timeoutMs = 30_000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (child.exitCode !== null)
      throw new Error(`${GANYMEDE_BIN} serve exited with ${child.exitCode}`);
    try {
      if ((await fetch(`${url}/api/status?token=${TOKEN}`)).ok) return;
    } catch {
      // Not listening yet.
    }
    await new Promise(r => setTimeout(r, 200));
  }
  throw new Error(`${GANYMEDE_BIN} serve did not answer at ${url} in ${timeoutMs} ms`);
}

/** The prebuilt extensions the server's JupyterLab lists. */
async function extensions(url: string): Promise<string[]> {
  const res = await fetch(`${url}/lab/api/extensions?token=${TOKEN}`);
  if (!res.ok) throw new Error(`GET /lab/api/extensions: ${res.status}`);
  const body = await res.json();
  return (body as { name: string }[]).map(e => e.name);
}

export default async function globalSetup() {
  const built = join(BUILT, 'package.json');
  if (!existsSync(built) || !JSON.parse(readFileSync(built, 'utf8')).jupyterlab?._build) {
    throw new Error(
      'the extension is not built: run `npm run build` in packages/jupyterlab-device',
    );
  }
  const staticDir = labStatic();
  rmSync(WORK_DIR, { recursive: true, force: true });
  mkdirSync(ROOT_DIR, { recursive: true });
  const extDir = join(WORK_DIR, 'labextensions');
  cpSync(BUILT, join(extDir, EXTENSION), { recursive: true });

  const children: ChildProcess[] = [];
  const start = async (name: string, url: string, extra: string[]) => {
    const dir = join(WORK_DIR, name);
    for (const sub of ['data', 'xdg', 'jupyter']) mkdirSync(join(dir, sub), { recursive: true });
    const child = spawn(
      GANYMEDE_BIN,
      [
        'serve',
        '--own-server',
        '--port',
        new URL(url).port,
        '--token',
        TOKEN,
        '--root-dir',
        ROOT_DIR,
        '--default-kernel',
        KERNEL,
        '--static-dir',
        staticDir,
        '--config-dir',
        join(dir, 'jupyter'),
        ...extra,
      ],
      {
        stdio: ['ignore', 'inherit', 'inherit'],
        env: {
          ...process.env,
          GANYMEDE_DATA_DIR: join(dir, 'data'),
          XDG_CONFIG_HOME: join(dir, 'xdg'),
          JUPYTER_CONFIG_DIR: join(dir, 'jupyter'),
        },
      },
    );
    children.push(child);
    await new Promise<void>((resolve, reject) => {
      child.once('spawn', resolve);
      child.once('error', e =>
        reject(new Error(`could not start ${GANYMEDE_BIN} (set GANYMEDE_BIN): ${e.message}`)),
      );
    });
    await waitForServer(child, url);
  };
  const stop = async () => {
    for (const child of children) {
      if (child.exitCode !== null) continue;
      const exited = new Promise(r => child.once('exit', r));
      child.kill('SIGTERM');
      await Promise.race([exited, new Promise(r => setTimeout(r, 5_000))]);
      if (child.exitCode === null) child.kill('SIGKILL');
    }
    rmSync(WORK_DIR, { recursive: true, force: true });
  };

  try {
    await start('with', WITH_URL, ['--labextensions-path', extDir]);
    await start('without', WITHOUT_URL, []);
    // Say so up front when the setup is wrong, not as a test timeout.
    const specs = await (await fetch(`${WITH_URL}/api/kernelspecs?token=${TOKEN}`)).json();
    if (!specs.kernelspecs?.[KERNEL]) {
      throw new Error(
        `kernelspec ${KERNEL} not found: npm install -g @tlockney/cdp-kernel && cdp-kernel install --runtime node`,
      );
    }
    if (!(await extensions(WITH_URL)).includes(EXTENSION)) {
      throw new Error(`${WITH_URL}'s JupyterLab doesn't list ${EXTENSION}`);
    }
    if ((await extensions(WITHOUT_URL)).includes(EXTENSION)) {
      throw new Error(`${WITHOUT_URL}'s JupyterLab lists ${EXTENSION}; it must not`);
    }
  } catch (err) {
    await stop();
    throw err;
  }
  return stop;
}
