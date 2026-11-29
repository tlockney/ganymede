// User-started Python package installs for the Pyodide kernel (#294):
// mocked-network tests covering both "Install Python packages from the internet"
// ON (default) and OFF, verifying zero startup network traffic, offline bundled
// packages, PyPI pure-Python & pyemscripten_2026_0 wheels, the Pyodide 314 CDN
// index, and clear error messages naming the setting when disabled.
// Needs no server, only the production build.
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { expect, test, type Locator, type Page } from '@playwright/test';
import { statusLine, toolbarMenu, useThisBrowser, waitForIdle, waitForReady } from './helpers';

const SETTING_LABEL = 'Install Python packages from the internet';
const EXTERNAL_PY_HOSTS = /^https?:\/\/(cdn\.jsdelivr\.net|pypi\.org|files\.pythonhosted\.org)\//;

/** Reads the bundled Pyodide version so CDN route assertions track package.json. */
const PYODIDE_VERSION = (
  JSON.parse(readFileSync(join(process.cwd(), 'node_modules/pyodide/package.json'), 'utf8')) as {
    version: string;
  }
).version;

const CRC32_TABLE = (() => {
  const table = new Uint32Array(256);
  for (let i = 0; i < 256; i++) {
    let c = i;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    table[i] = c >>> 0;
  }
  return table;
})();

function crc32(data: Buffer): number {
  let c = 0xffffffff;
  for (let i = 0; i < data.length; i++) {
    c = CRC32_TABLE[(c ^ data[i]!) & 0xff]! ^ (c >>> 8);
  }
  return (c ^ 0xffffffff) >>> 0;
}

/** Builds a valid uncompressed (STORE) ZIP archive in memory for synthetic `.whl` fixtures. */
function buildStoredZip(entries: ReadonlyArray<{ name: string; content: string }>): Buffer {
  const localParts: Buffer[] = [];
  const centralParts: Buffer[] = [];
  let offset = 0;

  for (const entry of entries) {
    const nameBytes = Buffer.from(entry.name, 'utf8');
    const dataBytes = Buffer.from(entry.content, 'utf8');
    const checksum = crc32(dataBytes);

    const local = Buffer.alloc(30 + nameBytes.length);
    local.writeUInt32LE(0x04034b50, 0);
    local.writeUInt16LE(20, 4);
    local.writeUInt16LE(0, 6);
    local.writeUInt16LE(0, 8);
    local.writeUInt16LE(0, 10);
    local.writeUInt16LE(0, 12);
    local.writeUInt32LE(checksum, 14);
    local.writeUInt32LE(dataBytes.length, 18);
    local.writeUInt32LE(dataBytes.length, 22);
    local.writeUInt16LE(nameBytes.length, 26);
    local.writeUInt16LE(0, 28);
    nameBytes.copy(local, 30);

    localParts.push(local, dataBytes);

    const central = Buffer.alloc(46 + nameBytes.length);
    central.writeUInt32LE(0x02014b50, 0);
    central.writeUInt16LE(20, 4);
    central.writeUInt16LE(20, 6);
    central.writeUInt16LE(0, 8);
    central.writeUInt16LE(0, 10);
    central.writeUInt16LE(0, 12);
    central.writeUInt16LE(0, 14);
    central.writeUInt32LE(checksum, 16);
    central.writeUInt32LE(dataBytes.length, 20);
    central.writeUInt32LE(dataBytes.length, 24);
    central.writeUInt16LE(nameBytes.length, 28);
    central.writeUInt16LE(0, 30);
    central.writeUInt16LE(0, 32);
    central.writeUInt16LE(0, 34);
    central.writeUInt16LE(0, 36);
    central.writeUInt32LE(0, 38);
    central.writeUInt32LE(offset, 42);
    nameBytes.copy(central, 46);

    centralParts.push(central);
    offset += local.length + dataBytes.length;
  }

  const centralSize = centralParts.reduce((sum, buf) => sum + buf.length, 0);
  const eocd = Buffer.alloc(22);
  eocd.writeUInt32LE(0x06054b50, 0);
  eocd.writeUInt16LE(0, 4);
  eocd.writeUInt16LE(0, 6);
  eocd.writeUInt16LE(entries.length, 8);
  eocd.writeUInt16LE(entries.length, 10);
  eocd.writeUInt32LE(centralSize, 12);
  eocd.writeUInt32LE(offset, 16);
  eocd.writeUInt16LE(0, 20);

  return Buffer.concat([...localParts, ...centralParts, eocd]);
}

function makeWheel(options: {
  distName: string;
  importName: string;
  version: string;
  tag: string;
  body: string;
}): { filename: string; bytes: Buffer; sha256: string } {
  const { distName, importName, version, tag, body } = options;
  const distInfo = `${importName}-${version}.dist-info`;
  const bytes = buildStoredZip([
    { name: `${importName}/__init__.py`, content: body },
    {
      name: `${distInfo}/METADATA`,
      content: `Metadata-Version: 2.1\nName: ${distName}\nVersion: ${version}\n`,
    },
    {
      name: `${distInfo}/WHEEL`,
      content: `Wheel-Version: 1.0\nGenerator: ganymede-e2e\nRoot-Is-Purelib: true\nTag: ${tag}\n`,
    },
    { name: `${distInfo}/RECORD`, content: '' },
  ]);
  const sha256 = createHash('sha256').update(bytes).digest('hex');
  return { filename: `${importName}-${version}-${tag}.whl`, bytes, sha256 };
}

/** Runs `code` in code cell `index` with Shift+Enter and returns that cell. */
async function runCell(page: Page, code: string, index: number): Promise<Locator> {
  const cell = page.locator('.jp-CodeCell').nth(index);
  await expect(cell).toBeVisible({ timeout: 30_000 });
  await cell.locator('.cm-content').click();
  await page.keyboard.insertText(code);
  await page.keyboard.press('Shift+Enter');
  return cell;
}

test('Pyodide package installs obey "Install Python packages from the internet" (mocked network)', async ({
  page,
}) => {
  test.setTimeout(240_000);

  const demoPkg = makeWheel({
    distName: 'demo-pkg',
    importName: 'demo_pkg',
    version: '0.1.0',
    tag: 'py3-none-any',
    body: 'GREETING = "HELLO_FROM_MOCKED_PYPI"\n',
  });
  const wasmDemo = makeWheel({
    distName: 'wasm-demo',
    importName: 'wasm_demo',
    version: '0.1.0',
    tag: 'cp314-cp314-pyemscripten_2026_0_wasm32',
    body: 'ABI = "PYEMSCRIPTEN_2026_0_OK"\n',
  });

  const externalRequests: string[] = [];

  await page.context().route(EXTERNAL_PY_HOSTS, route => {
    const url = route.request().url();
    externalRequests.push(url);

    if (url === 'https://pypi.org/simple/demo-pkg/' || url === 'https://pypi.org/simple/demo-pkg') {
      return route.fulfill({
        status: 200,
        headers: {
          'content-type': 'application/vnd.pypi.simple.v1+json',
          'access-control-allow-origin': '*',
        },
        body: JSON.stringify({
          name: 'demo-pkg',
          versions: ['0.1.0'],
          files: [
            {
              filename: demoPkg.filename,
              url: `https://files.pythonhosted.org/packages/${demoPkg.filename}`,
              hashes: { sha256: demoPkg.sha256 },
              yanked: false,
            },
          ],
        }),
      });
    }

    if (
      url === 'https://pypi.org/simple/wasm-demo/' ||
      url === 'https://pypi.org/simple/wasm-demo'
    ) {
      return route.fulfill({
        status: 200,
        headers: {
          'content-type': 'application/vnd.pypi.simple.v1+json',
          'access-control-allow-origin': '*',
        },
        body: JSON.stringify({
          name: 'wasm-demo',
          versions: ['0.1.0'],
          files: [
            {
              filename: wasmDemo.filename,
              url: `https://files.pythonhosted.org/packages/${wasmDemo.filename}`,
              hashes: { sha256: wasmDemo.sha256 },
              yanked: false,
            },
          ],
        }),
      });
    }

    if (url === `https://files.pythonhosted.org/packages/${demoPkg.filename}`) {
      return route.fulfill({
        status: 200,
        headers: {
          'content-type': 'application/octet-stream',
          'access-control-allow-origin': '*',
        },
        body: demoPkg.bytes,
      });
    }

    if (url === `https://files.pythonhosted.org/packages/${wasmDemo.filename}`) {
      return route.fulfill({
        status: 200,
        headers: {
          'content-type': 'application/octet-stream',
          'access-control-allow-origin': '*',
        },
        body: wasmDemo.bytes,
      });
    }

    if (url.startsWith(`https://cdn.jsdelivr.net/pyodide/v${PYODIDE_VERSION}/full/`)) {
      return route.fulfill({
        status: 404,
        headers: {
          'content-type': 'text/plain',
          'access-control-allow-origin': '*',
        },
        body: 'mocked pyodide cdn',
      });
    }

    return route.abort();
  });

  await page.goto('/');
  await useThisBrowser(page);
  await expect(page.getByRole('button', { name: /This browser/ })).toBeVisible({ timeout: 60_000 });

  await page.getByRole('button', { name: 'New Notebook' }).first().click();
  await expect(page.locator('.jp-Cell').first()).toBeVisible({ timeout: 60_000 });
  await waitForReady(page);

  // Switch to Python (Pyodide).
  await statusLine(page).click();
  await page.getByRole('menuitemradio', { name: 'Python (Pyodide)' }).click();
  await expect(statusLine(page)).toHaveAccessibleName(/Python \(Pyodide\)/, { timeout: 30_000 });

  // --- Case 1: Setting ON (default) ---

  // 1a. Kernel startup and clean In[1] / _i / input_hist_raw make ZERO external requests.
  const cell0 = await runCell(
    page,
    'import numpy as np\nprint("START_OK", int(np.arange(4).sum()), len(In), repr(_i), len(get_ipython().history_manager.input_hist_raw))',
    0,
  );
  await expect(
    cell0.locator('.jp-OutputArea-output').filter({ hasText: "START_OK 6 2 '' 2" }),
  ).toBeVisible({ timeout: 120_000 });
  await waitForIdle(page, 60_000);
  expect(externalRequests).toEqual([]);

  // 1b. Importing an unbundled package without installing makes ZERO external requests.
  const cell1 = await runCell(page, 'import scipy', 1);
  await expect(
    cell1.locator('.jp-OutputArea-output').filter({ hasText: 'ModuleNotFoundError' }),
  ).toBeVisible({ timeout: 30_000 });
  await waitForIdle(page, 30_000);
  expect(externalRequests).toEqual([]);

  // 1c. %pip install fetches a pure-Python wheel from mocked PyPI and imports it cleanly.
  const cell2 = await runCell(
    page,
    '%pip install demo-pkg\nimport demo_pkg\nprint(demo_pkg.GREETING)',
    2,
  );
  await expect(
    cell2.locator('.jp-OutputArea-output').filter({ hasText: 'HELLO_FROM_MOCKED_PYPI' }),
  ).toBeVisible({ timeout: 60_000 });
  await waitForIdle(page, 30_000);
  expect(externalRequests).toContain('https://pypi.org/simple/demo-pkg/');
  expect(externalRequests).toContain(`https://files.pythonhosted.org/packages/${demoPkg.filename}`);

  // 1d. Direct micropip.install fetches a pyemscripten_2026_0_wasm32 wheel from mocked PyPI.
  const cell3 = await runCell(
    page,
    'import micropip\nawait micropip.install("wasm-demo")\nimport wasm_demo\nprint(wasm_demo.ABI)',
    3,
  );
  await expect(
    cell3.locator('.jp-OutputArea-output').filter({ hasText: 'PYEMSCRIPTEN_2026_0_OK' }),
  ).toBeVisible({ timeout: 60_000 });
  await waitForIdle(page, 30_000);
  expect(externalRequests).toContain('https://pypi.org/simple/wasm-demo/');
  expect(externalRequests).toContain(
    `https://files.pythonhosted.org/packages/${wasmDemo.filename}`,
  );

  // 1e. Unbundled Pyodide package resolves from the matching Pyodide 314 CDN index (not PyPI).
  externalRequests.length = 0;
  const cell4 = await runCell(page, '%pip install scipy', 4);
  await expect(cell4.locator('.jp-OutputArea-output').first()).toBeVisible({ timeout: 60_000 });
  await waitForIdle(page, 30_000);
  expect(
    externalRequests.some(u =>
      u.startsWith(`https://cdn.jsdelivr.net/pyodide/v${PYODIDE_VERSION}/full/scipy-`),
    ),
  ).toBe(true);
  expect(externalRequests.some(u => u.includes('pypi.org'))).toBe(false);

  // --- Case 2: Setting OFF ---

  // Turn OFF "Install Python packages from the internet" in Settings and save.
  await page.keyboard.press('Escape');
  await page.getByRole('button', { name: 'Settings' }).click();
  const checkbox = page.getByRole('checkbox', { name: SETTING_LABEL });
  await expect(checkbox).toBeChecked();
  await checkbox.uncheck();
  await expect(checkbox).not.toBeChecked();
  await page.getByRole('button', { name: 'Save' }).click();

  // Restart Python kernel so the updated setting takes effect.
  await toolbarMenu(page, 'More run actions', 'Restart Kernel');
  await waitForIdle(page, 120_000);
  externalRequests.length = 0;

  // 2a. Bundled packages still load offline with ZERO external requests.
  const cell5 = await runCell(
    page,
    'import numpy as np\nprint("OFFLINE_NUMPY", int(np.array([10, 20, 12]).sum()))',
    5,
  );
  await expect(
    cell5.locator('.jp-OutputArea-output').filter({ hasText: 'OFFLINE_NUMPY 42' }),
  ).toBeVisible({ timeout: 90_000 });
  await waitForIdle(page, 30_000);
  expect(externalRequests).toEqual([]);

  // 2b. %pip install -v (keep_going=True) fails with an error naming the setting and ZERO external requests.
  const cell6 = await runCell(page, '%pip install -v demo-pkg', 6);
  await expect(
    cell6.locator('.jp-OutputArea-output').filter({ hasText: SETTING_LABEL }),
  ).toBeVisible({ timeout: 30_000 });
  await waitForIdle(page, 30_000);
  expect(externalRequests).toEqual([]);

  // 2c. Direct micropip.install also fails naming the setting with ZERO external requests.
  const cell7 = await runCell(page, 'import micropip\nawait micropip.install("demo-pkg")', 7);
  await expect(
    cell7.locator('.jp-OutputArea-output').filter({ hasText: SETTING_LABEL }),
  ).toBeVisible({ timeout: 30_000 });
  await waitForIdle(page, 30_000);
  expect(externalRequests).toEqual([]);

  // 2d. Unbundled Pyodide package fails naming the setting with ZERO CDN/PyPI requests.
  const cell8 = await runCell(page, '%pip install scipy', 8);
  await expect(
    cell8.locator('.jp-OutputArea-output').filter({ hasText: SETTING_LABEL }),
  ).toBeVisible({ timeout: 30_000 });
  await waitForIdle(page, 30_000);
  expect(externalRequests).toEqual([]);

  // 2e. Direct remote wheel URL also fails naming the setting with ZERO external requests.
  const cell9 = await runCell(
    page,
    `await micropip.install("https://files.pythonhosted.org/packages/${demoPkg.filename}")`,
    9,
  );
  await expect(
    cell9.locator('.jp-OutputArea-output').filter({ hasText: SETTING_LABEL }),
  ).toBeVisible({ timeout: 30_000 });
  await waitForIdle(page, 30_000);
  expect(externalRequests).toEqual([]);
});
