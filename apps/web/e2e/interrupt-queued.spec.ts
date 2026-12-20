// An interrupt that arrives while no cell is running aborts the cells queued
// behind the busy request (#1398, cdp-kernel#578, shipped in cdp-kernel
// 0.20.0). "Busy with no cell running" here is a comm handler: the first cell
// registers a comm target whose handler spins for `HANDLER_MS`; the test opens
// that comm over a second connection to the same kernel, runs a second cell
// from the UI so it queues behind the handler, and taps the toolbar's
// Interrupt. On 0.19.0 the interrupt stopped the handler and the queued cell
// then ran; 0.20.0 also answers the queued cell as aborted (#1360).
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { expect, test } from '@playwright/test';
import { GANYMEDE_URL, KERNEL, ROOT_DIR, TOKEN } from './env';
import {
  openNotebook,
  openWithToken,
  outputs,
  removeFromServer,
  selectCell,
  waitForIdle,
} from './helpers';

const FILE = 'Interrupt queued.ipynb';
/** How long the comm handler spins. The queued cell may only run after it. */
const HANDLER_MS = 25_000;
/** Written by the queued cell, so the test passes only if that cell never ran. */
const MARKER = 'queued-cell-ran-1398';

const cell = (id: string, source: string) => ({
  cell_type: 'code',
  id,
  metadata: {},
  outputs: [],
  execution_count: null,
  source,
});

test.afterEach(() => removeFromServer(FILE));

/** Open a comm on `target` to the notebook's kernel, as a second client would. */
async function openComm(target: string): Promise<() => void> {
  const sessions = (await (await fetch(`${GANYMEDE_URL}/api/sessions?token=${TOKEN}`)).json()) as {
    path: string;
    kernel: { id: string };
  }[];
  const session = sessions.find(s => s.path === FILE);
  if (!session) throw new Error(`no session for ${FILE}`);
  const url = `${GANYMEDE_URL.replace(/^http/, 'ws')}/api/kernels/${session.kernel.id}/channels?token=${TOKEN}`;
  const ws = new WebSocket(url);
  await new Promise<void>((resolve, reject) => {
    ws.onopen = () => resolve();
    ws.onerror = () => reject(new Error('kernel channels WebSocket failed'));
  });
  ws.send(
    JSON.stringify({
      channel: 'shell',
      header: {
        msg_id: crypto.randomUUID(),
        msg_type: 'comm_open',
        session: crypto.randomUUID(),
        username: 'e2e',
        version: '5.3',
        date: new Date().toISOString(),
      },
      parent_header: {},
      metadata: {},
      content: { comm_id: crypto.randomUUID(), target_name: target, data: {} },
      buffers: [],
    }),
  );
  return () => ws.close();
}

test('an interrupt with no cell running aborts the cell queued behind a busy handler', async ({
  page,
}) => {
  writeFileSync(
    join(ROOT_DIR, FILE),
    JSON.stringify({
      nbformat: 4,
      nbformat_minor: 5,
      metadata: {
        kernelspec: {
          name: KERNEL,
          display_name: 'TypeScript (cdp-kernel, node)',
          language: 'typescript',
        },
      },
      cells: [
        cell(
          'handler',
          'jupyter.comm.registerTarget("busy-target", () => {\n' +
            `  const end = Date.now() + ${HANDLER_MS};\n` +
            '  while (Date.now() < end) {}\n' +
            '});\n' +
            'console.log("target registered");',
        ),
        cell('queued', `console.log("${MARKER}");`),
      ],
    }),
  );
  await openWithToken(page);
  await openNotebook(page, FILE);

  // The first cell registers the target and ends: the kernel is idle again.
  await selectCell(page, 0);
  await page.keyboard.press('Shift+Enter');
  await expect(outputs(page).filter({ hasText: 'target registered' })).toBeVisible({
    timeout: 60_000,
  });
  await waitForIdle(page);

  // Busy with a handler, no cell running.
  const close = await openComm('busy-target');
  try {
    await expect(page.locator('.toolbar .status-line .status-dot')).toHaveClass(/\bs-busy\b/, {
      timeout: 30_000,
    });
    // The second cell queues behind it: the UI shows it running.
    const queued = page.locator('.jp-Cell').nth(1);
    await selectCell(page, 1);
    await page.keyboard.press('ControlOrMeta+Enter');
    await expect(queued.locator('.gn-meta-state')).toHaveText(/Running|Queued/);
    const interrupt = page
      .locator('.toolbar')
      .getByRole('button', { name: 'Interrupt', exact: true });
    await expect(interrupt).toBeEnabled();
    await interrupt.click();

    // The kernel answers the queued cell as aborted: the cell leaves the
    // running state with no output and no execution count. On 0.19.0 the queued
    // cell ran instead, so the "Not run", no-output and marker checks below are
    // what fail there.
    await expect(queued.locator('.gn-meta-state')).toHaveText('', { timeout: 10_000 });
    await expect(queued.locator('.gn-meta-count')).toHaveText('Not run');
    await expect(queued.getByRole('button', { name: 'Interrupt' })).toHaveCount(0);
    await waitForIdle(page, HANDLER_MS + 30_000);
    // The cell never ran: its marker is in no output and it has no outputs.
    await expect(queued.locator('.jp-OutputArea-output')).toHaveCount(0);
    await expect(outputs(page).filter({ hasText: MARKER })).toHaveCount(0);
  } finally {
    close();
  }
});
