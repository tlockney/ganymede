// Signature help, go to definition (F12) and rename (F2) across cells
// (#676, #680) against cdp-kernel's `cdp-kernel.language.v1` comm on the
// server's `cdp-node` kernel; and the agent's code_check and code_definition
// paths (#1174).
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { expect, test } from '@playwright/test';
import { ROOT_DIR } from './env';
import { openNotebook, openWithToken, removeFromServer, selectCell, waitForIdle } from './helpers';

const NOTEBOOK = 'language-features.ipynb';

const EMPTY_NOTEBOOK = JSON.stringify(
  {
    nbformat: 4,
    nbformat_minor: 5,
    metadata: {
      kernelspec: {
        name: 'cdp-node',
        display_name: 'TypeScript (cdp-kernel, node)',
        language: 'typescript',
      },
      language_info: { name: 'typescript' },
    },
    cells: [
      {
        cell_type: 'code',
        id: 'cell-decl',
        metadata: {},
        source: [],
        outputs: [],
        execution_count: null,
      },
      {
        cell_type: 'code',
        id: 'cell-call',
        metadata: {},
        source: [],
        outputs: [],
        execution_count: null,
      },
    ],
  },
  null,
  2,
);

test.beforeEach(() => {
  writeFileSync(join(ROOT_DIR, NOTEBOOK), EMPTY_NOTEBOOK);
});

test.afterEach(async () => {
  await removeFromServer(NOTEBOOK);
});

test('signature help, Escape keeping edit mode, F12 definition and F2 rename across cells', async ({
  page,
}) => {
  await openWithToken(page);
  await openNotebook(page, NOTEBOOK);

  const cells = page.locator('.jp-CodeCell');
  const first = cells.nth(0);
  const second = cells.nth(1);

  // Declare a typed function in the first cell and run it so the language service knows it.
  await first.locator('.cm-content').click();
  await page.keyboard.type('function add(a: number, b: number) { return a + b; }');
  await page.keyboard.press('Shift+Enter');
  await waitForIdle(page);

  // Type a call in the second cell; retry once TS finishes cold-starting if the first `(` arrives early.
  await second.locator('.cm-content').click();
  const tooltip = page.locator('.cm-signature-help');
  await expect(async () => {
    await page.keyboard.press('ControlOrMeta+a');
    await page.keyboard.press('Backspace');
    await page.keyboard.type('add(1');
    await expect(tooltip).toBeVisible({ timeout: 2_000 });
  }).toPass({ timeout: 30_000 });

  await expect(tooltip.locator('.cm-signature-label')).toContainText(
    'add(a: number, b: number): number',
  );
  await expect(tooltip.locator('.cm-signature-active')).toHaveText('a: number');

  // Typing `, ` advances the active parameter to the second argument.
  await page.keyboard.type(', ');
  await expect(tooltip.locator('.cm-signature-active')).toHaveText('b: number');

  // Escape dismisses signature help without leaving edit mode.
  await page.keyboard.press('Escape');
  await expect(tooltip).toHaveCount(0);
  await expect(page.locator('.jp-Notebook')).toHaveClass(/jp-mod-editMode/);
  await page.keyboard.type('2)');
  await expect(second.locator('.cm-content')).toContainText('add(1, 2)');

  // F12 on `add` in the second cell jumps to and selects its declaration in the first cell.
  await page.keyboard.press('Home');
  await page.keyboard.press('ArrowRight');
  await page.keyboard.press('F12');
  await expect(first).toHaveClass(/jp-mod-active/);
  await expect.poll(() => page.evaluate(() => window.getSelection()?.toString() ?? '')).toBe('add');

  // F2 renames the symbol across both cells.
  await page.keyboard.press('F2');
  const input = page.locator('.rename-prompt input');
  await expect(input).toBeVisible();
  await expect(input).toBeFocused();
  await expect(input).toHaveValue('add');
  await page.keyboard.type('sum');
  await page.keyboard.press('Enter');

  await expect(page.locator('.rename-prompt')).toHaveCount(0);
  await expect(first.locator('.cm-content')).toContainText(
    'function sum(a: number, b: number) { return a + b; }',
  );
  await expect(second.locator('.cm-content')).toContainText('sum(1, 2)');
});

const AGENT_NOTEBOOK = 'agent-code-tools.ipynb';

const cell = (type: 'code' | 'markdown', id: string, source: string) => ({
  cell_type: type,
  id,
  metadata: {},
  source: [source],
  ...(type === 'code' ? { outputs: [], execution_count: null } : {}),
});

test('agent code tools: check and definition against the real kernel (#1174)', async ({ page }) => {
  const notebook = JSON.parse(EMPTY_NOTEBOOK) as Record<string, unknown>;
  notebook.cells = [
    // Markdown before the definition too, so a notebook index (1) and the
    // kernel's code-cell index (0) differ.
    cell('markdown', 'cell-intro', 'A Markdown cell before the code cells.'),
    cell('code', 'cell-answer', 'const answer: number = 42;'),
    cell('markdown', 'cell-note', 'A Markdown cell between the code cells.'),
    cell('code', 'cell-use', 'answer.toFixed(1);'),
    // Only this cell runs, to start the kernel and its language comms.
    cell('code', 'cell-warm', '1;'),
  ];
  writeFileSync(join(ROOT_DIR, AGENT_NOTEBOOK), JSON.stringify(notebook, null, 2));
  try {
    await openWithToken(page);
    await openNotebook(page, AGENT_NOTEBOOK);

    const hook = `agentLanguage:${AGENT_NOTEBOOK}`;
    const hasHook = await page.evaluate(
      name => typeof (window as unknown as E2EWindow).__ganymedeE2E?.[name] === 'function',
      hook,
    );
    if (!hasHook) {
      throw new Error(
        'window.__ganymedeE2E is missing: the app under test is a production build. ' +
          'Build it with `npm run build:e2e` before `npm run e2e` (#1174).',
      );
    }

    const cells = page.locator('.jp-CodeCell');
    await expect(cells).toHaveCount(3);
    await selectCell(page, 4);
    await page.keyboard.press('ControlOrMeta+Enter');
    await waitForIdle(page);
    await expect(cells.nth(2).locator('.gn-cell-meta')).toContainText('In [1]');

    // The agent's service, as the pane builds it for the open notebook.
    const call = <T>(method: 'check' | 'definition', args: unknown[]): Promise<T> =>
      page.evaluate(
        ([name, m, a]) => {
          const get = (window as unknown as E2EWindow).__ganymedeE2E?.[name as string];
          const service = (get as () => Record<string, (...x: unknown[]) => unknown>)();
          return service[m as string]!(...(a as unknown[]));
        },
        [hook, method, args],
      ) as Promise<T>;

    // check: the kernel's type error for code that hasn't run, and none for clean code.
    await expect(async () => {
      const bad = await call<Diag[] | null | 'unavailable'>('check', ['const n: number = "x";']);
      expect(Array.isArray(bad)).toBe(true);
      expect((bad as Diag[]).some(d => d.severity === 'error')).toBe(true);
    }).toPass({ timeout: 30_000 });
    const bad = (await call<Diag[]>('check', ['const n: number = "x";'])).filter(
      d => d.severity === 'error',
    );
    expect(bad[0]!.message).toMatch(/string|number/);
    expect(await call('check', ['const ok: number = 1;'])).toEqual([]);

    // Neither check marked a cell or ran one.
    await expect(page.locator('.jp-Cell .cm-lintRange')).toHaveCount(0);
    await expect(cells.nth(0).locator('.gn-cell-meta')).not.toContainText('In [');
    await expect(cells.nth(1).locator('.gn-cell-meta')).not.toContainText('In [');

    // definition: `answer` in notebook cell 3 is declared in notebook cell 1
    // (code cell 0), across the Markdown cell at index 2.
    const spots = await call<Spot[] | null | 'unavailable'>('definition', [3, 2]);
    expect(Array.isArray(spots)).toBe(true);
    const found = spots as Spot[];
    expect(found.length).toBeGreaterThan(0);
    for (const spot of found) expect(spot.cell).toBe(1);
    const source = 'const answer: number = 42;';
    const from = source.indexOf('answer');
    expect(found.some(s => s.start <= from && s.end >= from + 'answer'.length)).toBe(true);
    // A Markdown cell has no definitions.
    expect(await call('definition', [2, 0])).toBeNull();
  } finally {
    await removeFromServer(AGENT_NOTEBOOK);
  }
});

interface Diag {
  severity: string;
  message: string;
  code?: number;
}
interface Spot {
  cell: number;
  start: number;
  end: number;
}
interface E2EWindow {
  __ganymedeE2E?: Record<string, unknown>;
}
