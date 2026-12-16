// The journal view (#184): a notebook an agent kept opens as a journal, with
// provenance in the gutter and code folded; the composer adds a note and an
// @agent request through the room, and they land in the notebook and on disk.
import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { crc32, deflateSync } from 'node:zlib';
import { expect, test, type Browser, type Page } from '@playwright/test';
import { APP_URL, ROOT_DIR, TOKEN } from './env';
import { McpClient } from './mcp-client';
import {
  openWithToken,
  removeFromServer,
  sidebarItem,
  tabTo,
  toolbarMenu,
  waitForReady,
} from './helpers';

const FREMONT = 'Fremont Bridge.ipynb';
/** The first cell of "4. Workdays and weekends", in the Fremont Bridge journal. */
const SECTION_4 = '57ee196d3903';

const FILE = 'Journal e2e.ipynb';

const agent = (mode: string, extra: Record<string, unknown> = {}) => ({
  ganymede: { agent: { by: 'claude-code', mode, at: '2026-11-19T10:00:00Z', ...extra } },
});

test.beforeEach(() => {
  const notebook = {
    nbformat: 4,
    nbformat_minor: 5,
    metadata: { kernelspec: { name: 'cdp-node', display_name: 'Node', language: 'typescript' } },
    cells: [
      { cell_type: 'markdown', id: 'n1', source: '# Trend', metadata: agent('note') },
      {
        cell_type: 'code',
        id: 'c1',
        source: 'const rows = [1, 2, 3];\nrows.length',
        execution_count: 1,
        metadata: agent('executed', {
          history: [{ source: 'const rows = [1];', by: 'claude-code', at: '2026-11-19T09:00:00Z' }],
        }),
        outputs: [
          {
            output_type: 'execute_result',
            execution_count: 1,
            data: { 'text/plain': '3' },
            metadata: {},
          },
        ],
      },
      { cell_type: 'markdown', id: 'p1', source: 'A person’s remark', metadata: {} },
    ],
  };
  writeFileSync(join(ROOT_DIR, FILE), JSON.stringify(notebook));
});

test.afterEach(async () => {
  await removeFromServer(FILE, FREMONT);
});

// The notebook view's header shows the eyebrow too (#852). Eyebrow, title
// and status line need more than 52px, so outside touch layouts the main
// column's header grows to 64px while it has one; at 52 the eyebrow was cut
// off at the top. The sidebar's rows stay where they are (#812).
test('fits the eyebrow inside the notebook view’s header (#852)', async ({ page }) => {
  await openWithToken(page);
  // The sidebar's first row; the lists below it gain Recents and an Outline.
  const titlebar = page.locator('.sidebar-titlebar');
  const before = (await titlebar.boundingBox())!;
  await sidebarItem(page, 'Journal e2e').click();
  await expect(page.getByRole('region', { name: `Journal of ${FILE}` })).toBeVisible();
  await page
    .getByRole('group', { name: 'View: Journal' })
    .getByRole('button', { name: 'Notebook' })
    .click();
  await expect(page.locator('.jp-Cell')).toHaveCount(3);
  const eyebrow = page.locator('.toolbar .title-eyebrow');
  await expect(eyebrow).toHaveText(/^typescript · /i);
  const [toolbar, box, after] = await Promise.all([
    page.locator('.toolbar').boundingBox(),
    eyebrow.boundingBox(),
    titlebar.boundingBox(),
  ]);
  expect(toolbar!.height).toBe(64);
  expect(box!.y).toBeGreaterThanOrEqual(toolbar!.y);
  expect(box!.y + box!.height).toBeLessThanOrEqual(toolbar!.y + toolbar!.height);
  expect(after!.height).toBe(before.height);

  // Sheets and the command palette render outside .window, so --toolbar-h
  // must sit on :root for them to start below the 64px header (#866).
  await toolbarMenu(page, 'More', 'Command Palette…');
  const palette = page.getByRole('dialog', { name: 'Command palette' });
  await expect(palette).toBeVisible();
  // Wait for the `.sheet` drop animation (translateY(-16px)) to settle past the header.
  await expect
    .poll(async () => (await palette.boundingBox())?.y ?? 0)
    .toBeGreaterThanOrEqual(toolbar!.y + toolbar!.height);
  const afterPalette = await titlebar.boundingBox();
  expect(afterPalette!.height).toBe(before.height);
});

// The Apple apps draw no toolbar (`chrome=native`, #205), so the page itself
// says what the notebook is, as the toolbar's eyebrow does: above the first
// cell, in the cells' column, with the notebook starting below it (#867).
test('says what the notebook is above its first cell with the native chrome (#867)', async ({
  page,
}) => {
  await page.goto(`/?token=${TOKEN}&kernels=server&chrome=native&open=${encodeURIComponent(FILE)}`);
  const journal = page.getByRole('region', { name: `Journal of ${FILE}` });
  await expect(journal).toBeVisible();
  // The journal's header has the eyebrow while the journal shows.
  await expect(page.locator('.page-eyebrow')).toHaveCount(0);
  await journal.getByRole('button', { name: 'Open as Notebook' }).click();
  await expect(page.locator('.jp-Cell')).toHaveCount(3);

  await expect(page.locator('.toolbar')).toHaveCount(0);
  const eyebrow = page.locator('.page-eyebrow');
  await expect(eyebrow).toHaveText(/^typescript · /);
  const [line, notebook, first] = await Promise.all([
    eyebrow.boundingBox(),
    page.locator('.notebook-page').boundingBox(),
    page.locator('.jp-Cell').first().boundingBox(),
  ]);
  // Above the notebook's page, and the page starts below the line rather
  // than under it.
  expect(line!.y + line!.height).toBeLessThanOrEqual(notebook!.y + 0.5);
  expect(notebook!.y).toBeLessThanOrEqual(first!.y);
  // In the cells' column: the line's text starts where the cell's edge does.
  const textLeft = await eyebrow.evaluate(
    el => el.getBoundingClientRect().x + parseFloat(getComputedStyle(el).paddingLeft),
  );
  expect(textLeft).toBeCloseTo(first!.x, 0);
});

// A phone has no room for the line, an iPad does (#867): the CSS hides it
// at the phone's width, as `.touch-ui` is on both. A phone on its side is
// wider than a phone and shorter than an iPad, so its height hides it too.
for (const { name, width, height, shows } of [
  { name: 'a phone', width: 375, height: 800, shows: false },
  { name: 'a phone on its side', width: 852, height: 393, shows: false },
  { name: 'an iPad', width: 820, height: 1180, shows: true },
]) {
  test.describe(`the page eyebrow with the native chrome on ${name}`, () => {
    test.use({ viewport: { width, height }, hasTouch: true });

    test(`${shows ? 'shows' : 'hides'} the page eyebrow (#867)`, async ({ page }) => {
      await page.goto(
        `/?token=${TOKEN}&kernels=server&chrome=native&open=${encodeURIComponent(FILE)}`,
      );
      const journal = page.getByRole('region', { name: `Journal of ${FILE}` });
      await expect(journal).toBeVisible();
      await journal.getByRole('button', { name: 'Open as Notebook' }).click();
      await expect(page.locator('.jp-Cell')).toHaveCount(3);
      const eyebrow = page.locator('.page-eyebrow');
      if (shows) {
        await expect(eyebrow).toBeVisible();
      } else {
        await expect(eyebrow).toBeHidden();
        // A hidden line takes no room: the notebook's page starts at the
        // content's top, where it sits under the line (#867).
        const [notebook, content] = await Promise.all([
          page.locator('.notebook-page').boundingBox(),
          page.locator('.content:has(> .notebook-page)').boundingBox(),
        ]);
        expect(notebook!.y).toBe(content!.y);
      }
    });
  });
}

test('opens an agent’s notebook as a journal, and writes a note and a request', async ({
  page,
}) => {
  await openWithToken(page);
  await sidebarItem(page, 'Journal e2e').click();

  const journal = page.getByRole('region', { name: `Journal of ${FILE}` });
  await expect(journal).toBeVisible();
  // The header (#852): the language and the day of the earliest cell in an
  // eyebrow, then the title and who started it in the meta line.
  await expect(journal.locator('.journal-eyebrow')).toHaveText(/^typescript · /);
  await expect(journal.locator('.journal-title')).toHaveText('Journal e2e');
  await expect(journal.locator('.journal-meta')).toHaveText(/Started by claude-code · 3 cells/);
  const cells = journal.getByRole('article');
  await expect(cells).toHaveCount(3);
  await expect(cells.nth(0)).toContainText('Agent note');
  await expect(cells.nth(0).getByRole('heading', { name: 'Trend' })).toBeVisible();
  await expect(cells.nth(1)).toContainText('Agent ran it [1]');
  await expect(cells.nth(1)).toContainText('claude-code');
  await expect(cells.nth(2)).toContainText('Person');

  // Code is folded, the output is shown, and a tap unfolds.
  const fold = cells.nth(1).getByRole('button', { name: '▸ const rows = [1, 2, 3]; · 2 lines' });
  await expect(fold).toBeVisible();
  await expect(cells.nth(1).locator('.journal-output')).toContainText('3');
  await expect(cells.nth(1).locator('.journal-code')).toHaveCount(0);
  await fold.click();
  await expect(cells.nth(1).locator('.journal-code')).toContainText('rows.length');

  // The earlier source behind "rev 2".
  await cells
    .nth(1)
    .getByRole('button', { name: /Revision 2/ })
    .click();
  await expect(cells.nth(1).getByText('const rows = [1];')).toBeVisible();

  const field = journal.getByRole('textbox', { name: 'Write to the journal' });
  await field.fill('Flat after 2019');
  await journal.getByRole('button', { name: 'Add Note' }).click();
  await expect(cells).toHaveCount(4);
  await expect(cells.nth(3)).toContainText('Flat after 2019');
  await field.fill('does dropping 2019 change it?');
  await journal.getByRole('button', { name: 'Ask the agent' }).click();
  await expect(cells).toHaveCount(5);
  await expect(cells.nth(4)).toContainText('@agent does dropping 2019 change it?');

  // On disk once the server autosaves, as Markdown cells at the end.
  await expect
    .poll(() => {
      const saved = JSON.parse(readFileSync(join(ROOT_DIR, FILE), 'utf8')) as {
        cells: { cell_type: string; source: string | string[] }[];
      };
      return saved.cells.slice(3).map(c => [c.cell_type, [c.source].flat().join('')]);
    })
    .toEqual([
      ['markdown', 'Flat after 2019'],
      ['markdown', '@agent does dropping 2019 change it?'],
    ]);

  // The same room as a notebook.
  await journal.getByRole('button', { name: 'Open as Notebook' }).click();
  await expect(page.locator('.jp-Cell')).toHaveCount(5);
  await expect(journal).toBeHidden();
});

test('resolves a relative URL in an untrusted output without a page error (#704)', async ({
  page,
}) => {
  const errors: string[] = [];
  page.on('pageerror', e => errors.push(e.message));
  const notebook = JSON.parse(readFileSync(join(ROOT_DIR, FILE), 'utf8')) as {
    cells: unknown[];
  };
  notebook.cells.push({
    cell_type: 'code',
    id: 'h2',
    source: 'display(html)',
    execution_count: 2,
    metadata: agent('executed'),
    outputs: [
      {
        output_type: 'display_data',
        data: { 'text/html': '<b>rel</b><img src="x">' },
        metadata: {},
      },
    ],
  });
  writeFileSync(join(ROOT_DIR, FILE), JSON.stringify(notebook));

  await openWithToken(page);
  await sidebarItem(page, 'Journal e2e').click();
  const journal = page.getByRole('region', { name: `Journal of ${FILE}` });
  // Rendered as HTML, not shown as raw text.
  const cell = journal.getByRole('article').nth(3);
  await expect(cell.locator('b')).toHaveText('rel');
  await expect(cell.locator('img')).toHaveCount(1);
  await expect(cell).not.toContainText('<img');

  await journal.getByRole('button', { name: 'Open as Notebook' }).click();
  await expect(page.locator('.jp-Cell')).toHaveCount(4);
  const output = page.locator('.jp-Cell').nth(3).locator('.jp-OutputArea');
  await expect(output.locator('b')).toHaveText('rel');
  // OutputArea catches a render error and shows it as stderr text, not a page error.
  await expect(output.locator('[data-mime-type="application/vnd.jupyter.stderr"]')).toHaveCount(0);
  await expect(output).not.toContainText('process is not defined');
  expect(errors.filter(m => m.includes('process is not defined'))).toEqual([]);
});

test('fits a phone: no sideways scroll and 44 px buttons', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 800 });
  await openWithToken(page);
  // The sidebar starts closed at this width and floats when shown; its
  // entry opens the file. Closed, it is still in the page, off to the side,
  // so `isVisible` can't tell whether to open it: open it always.
  await page.getByRole('button', { name: 'Show Sidebar' }).click();
  await sidebarItem(page, 'Journal e2e').click();
  const journal = page.getByRole('region', { name: `Journal of ${FILE}` });
  await expect(journal).toBeVisible();
  const overflow = await journal.evaluate(el => el.scrollWidth - el.clientWidth);
  expect(overflow).toBeLessThanOrEqual(0);
  // The earlier-versions panel stays inside the page.
  await journal.getByRole('button', { name: /Revision 2/ }).click();
  const panel = journal.getByRole('region', { name: 'Earlier versions' });
  await expect(panel).toBeVisible();
  const box = await panel.boundingBox();
  expect(box!.x).toBeGreaterThanOrEqual(0);
  expect(box!.x + box!.width).toBeLessThanOrEqual(390);
  expect(await journal.evaluate(el => el.scrollWidth - el.clientWidth)).toBeLessThanOrEqual(0);
  expect(
    await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth),
  ).toBeLessThanOrEqual(0);
  await journal.getByRole('button', { name: /Revision 2/ }).click();
  // The composer is two buttons until one is used (#816).
  await expect(journal.getByRole('textbox', { name: 'Write to the journal' })).toHaveCount(0);
  for (const name of ['Add note', 'Ask the agent', 'Open as Notebook']) {
    const box = await journal.getByRole('button', { name }).boundingBox();
    expect(box!.height).toBeGreaterThanOrEqual(44);
  }
});

test('writes a note from the phone composer, which collapses again (#816)', async ({ page }) => {
  await page.setViewportSize({ width: 390, height: 800 });
  await openWithToken(page);
  await page.getByRole('button', { name: 'Show Sidebar' }).click();
  await sidebarItem(page, 'Journal e2e').click();
  const journal = page.getByRole('region', { name: `Journal of ${FILE}` });
  const add = journal.getByRole('button', { name: 'Add note' });
  const ask = journal.getByRole('button', { name: 'Ask the agent' });
  // Side by side, across the width.
  const [a, b] = [(await add.boundingBox())!, (await ask.boundingBox())!];
  expect(Math.abs(a.y - b.y)).toBeLessThan(1);
  expect(a.width + b.width).toBeGreaterThan(390 * 0.8);

  await add.click();
  const field = journal.getByRole('textbox', { name: 'Write to the journal' });
  await expect(field).toBeFocused();
  await expect(field).toHaveAttribute('placeholder', 'A note for the journal');
  await field.fill('Saw it on the phone');
  // Cancel keeps the draft for the next time.
  await journal.getByRole('button', { name: 'Cancel' }).click();
  await expect(field).toHaveCount(0);
  await add.click();
  await expect(field).toHaveValue('Saw it on the phone');
  await journal.getByRole('button', { name: 'Add Note' }).click();
  const cells = journal.getByRole('article');
  await expect(cells).toHaveCount(4);
  await expect(cells.nth(3)).toContainText('Saw it on the phone');
  await expect(field).toHaveCount(0);
  await expect(add).toBeVisible();
});

/** A solid gray PNG, `width` × `height`, base64: a wide chart's stand-in. */
function png(width: number, height: number): string {
  const chunk = (type: string, data: Buffer) => {
    const len = Buffer.alloc(4);
    len.writeUInt32BE(data.length);
    const body = Buffer.concat([Buffer.from(type, 'ascii'), data]);
    const crc = Buffer.alloc(4);
    crc.writeUInt32BE(crc32(body));
    return Buffer.concat([len, body, crc]);
  };
  const header = Buffer.alloc(13);
  header.writeUInt32BE(width, 0);
  header.writeUInt32BE(height, 4);
  header.set([8, 0, 0, 0, 0], 8); // 8-bit grayscale
  const row = Buffer.concat([Buffer.from([0]), Buffer.alloc(width, 0x80)]);
  const pixels = deflateSync(Buffer.concat(Array.from({ length: height }, () => row)));
  return Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    chunk('IHDR', header),
    chunk('IDAT', pixels),
    chunk('IEND', Buffer.alloc(0)),
  ]).toString('base64');
}

/**
 * A journal like the Fremont Bridge one (#798): wide Markdown and HTML
 * tables, wide images in Markdown (an attachment) and in outputs, long
 * unbroken text in Markdown and in a stream, and a long line of code.
 */
function richJournal() {
  const columns = Array.from({ length: 12 }, (_, i) => `Counter column ${i + 1}`);
  const markdownTable = [
    `| ${columns.join(' | ')} |`,
    `| ${columns.map(() => '---:').join(' | ')} |`,
    ...[2019, 2020, 2021].map(y => `| ${columns.map((_, i) => `${y}-${1000 + i}`).join(' | ')} |`),
  ].join('\n');
  const htmlTable =
    '<table class="dataframe"><thead><tr>' +
    columns.map(c => `<th>${c}</th>`).join('') +
    '</tr></thead><tbody><tr>' +
    columns.map((_, i) => `<td>${123456 + i}</td>`).join('') +
    '</tr></tbody></table>';
  // No hyphens or other break points: only overflow-wrap can break it.
  const longWord = 'https://data.seattle.gov/' + 'fremontbridgebicyclecounter'.repeat(14);
  const chart = png(1600, 60);
  const cells = [
    { cell_type: 'markdown', id: 'r0', source: '# Fremont Bridge', metadata: agent('note') },
    {
      cell_type: 'markdown',
      id: 'r1',
      source: `## Totals by counter\n\n${markdownTable}`,
      metadata: agent('note'),
    },
    {
      cell_type: 'markdown',
      id: 'r2',
      source: `Source: ${longWord}\n\n\`\`\`\n${'x'.repeat(300)}\n\`\`\``,
      metadata: agent('note'),
    },
    {
      cell_type: 'markdown',
      id: 'r3',
      source: '![daily counts](attachment:chart.png)',
      attachments: { 'chart.png': { 'image/png': chart } },
      metadata: agent('note'),
    },
    {
      cell_type: 'code',
      id: 'r4',
      source: 'df.pivot_table()',
      execution_count: 1,
      metadata: agent('executed'),
      outputs: [
        {
          output_type: 'execute_result',
          execution_count: 1,
          data: { 'text/html': htmlTable, 'text/plain': 'table' },
          metadata: {},
        },
      ],
    },
    {
      cell_type: 'code',
      id: 'r5',
      source: 'plot(daily)',
      execution_count: 2,
      metadata: agent('executed'),
      outputs: [
        { output_type: 'stream', name: 'stdout', text: longWord },
        { output_type: 'display_data', data: { 'image/png': chart }, metadata: {} },
      ],
    },
    {
      cell_type: 'markdown',
      id: 'r6',
      source: '| a | b |\n| --- | --- |\n| 1 | 2 |',
      metadata: agent('note'),
    },
    {
      cell_type: 'markdown',
      id: 'r7',
      source: '$$' + Array.from({ length: 60 }, (_, i) => `x_{${i}}`).join('+') + '$$',
      metadata: agent('note'),
    },
  ];
  return {
    nbformat: 4,
    nbformat_minor: 5,
    metadata: { kernelspec: { name: 'cdp-node', display_name: 'Node', language: 'typescript' } },
    cells,
  };
}

for (const { name, width, height } of [
  { name: 'a phone', width: 390, height: 844 },
  { name: 'a desktop', width: 1280, height: 820 },
]) {
  test(`keeps wide content in its own scroll box on ${name} (#798)`, async ({ page }) => {
    writeFileSync(join(ROOT_DIR, FILE), JSON.stringify(richJournal()));
    await page.setViewportSize({ width, height });
    await openWithToken(page);
    const sidebar = page.getByRole('button', { name: 'Show Sidebar' });
    if (width < 600) await sidebar.click();
    await sidebarItem(page, 'Journal e2e').click();
    const journal = page.getByRole('region', { name: `Journal of ${FILE}` });
    const cells = journal.getByRole('article');
    await expect(cells).toHaveCount(8);
    // Everything has rendered: the tables, both images and the equation.
    await expect(journal.locator('table')).toHaveCount(3);
    const tables = journal.locator('table').filter({ hasText: 'Counter column 12' });
    await expect(tables).toHaveCount(2);
    const equation = cells.nth(7).locator("mjx-container[display='true']");
    await expect(equation).toHaveCount(1);
    const images = journal.locator('img');
    await expect(images).toHaveCount(2);
    await expect(cells.nth(5).locator('img')).toHaveCount(1);
    await expect
      .poll(() => images.evaluateAll(els => els.every(i => (i as HTMLImageElement).complete)))
      .toBe(true);

    // No sideways scroll: not the page, not the journal, not its scroll area.
    const scroll = journal.locator('.journal-scroll');
    expect(await scroll.evaluate(el => el.scrollWidth - el.clientWidth)).toBeLessThanOrEqual(0);
    expect(await journal.evaluate(el => el.scrollWidth - el.clientWidth)).toBeLessThanOrEqual(0);
    expect(
      await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth),
    ).toBeLessThanOrEqual(0);

    // Each cell's body stays inside the column.
    const column = await journal.locator('.journal-content').evaluate(el => {
      const r = el.getBoundingClientRect();
      const s = getComputedStyle(el);
      return {
        left: r.left + parseFloat(s.paddingLeft),
        right: r.right - parseFloat(s.paddingRight),
      };
    });
    for (const box of await journal
      .locator('.journal-body')
      .evaluateAll(els => els.map(e => e.getBoundingClientRect().toJSON() as DOMRect))) {
      expect(box.left).toBeGreaterThanOrEqual(column.left - 0.5);
      expect(box.right).toBeLessThanOrEqual(column.right + 0.5);
    }

    // Images shrink to the column, keeping their shape (1600 × 60).
    for (const box of await images.evaluateAll(els =>
      els.map(e => e.getBoundingClientRect().toJSON() as DOMRect),
    )) {
      expect(box.right).toBeLessThanOrEqual(column.right + 0.5);
      expect(Math.abs(box.width / box.height - 1600 / 60)).toBeLessThan(0.5);
    }

    // Both tables are wider than the column and scroll in their own box:
    // the nearest scrollable ancestor is no wider than the column.
    for (const table of await tables.all()) {
      const local = await table.evaluate(el => {
        let box: HTMLElement | null = el as HTMLElement;
        while (
          box &&
          !(box.scrollWidth > box.clientWidth && getComputedStyle(box).overflowX !== 'visible')
        )
          box = box.parentElement;
        if (!box) return undefined;
        const r = box.getBoundingClientRect();
        return {
          scroller: box.classList.contains('journal-scroll'),
          left: r.left,
          right: r.right,
          before: box.scrollLeft,
          after: ((box.scrollLeft = 200), box.scrollLeft),
        };
      });
      expect(local).toBeDefined();
      expect(local!.scroller).toBe(false);
      expect(local!.right).toBeLessThanOrEqual(column.right + 0.5);
      expect(local!.after).toBeGreaterThan(local!.before);
    }
    // The long equation scrolls in its own box too.
    expect(await equation.evaluate(el => el.scrollWidth - el.clientWidth)).toBeGreaterThan(0);
    // ...sideways only. MathJax overhangs its box by a pixel or two
    // (scrollHeight stays above clientHeight whatever overflow-y is), so
    // what keeps it from scrolling vertically is overflow-y: hidden.
    expect(await equation.evaluate(el => getComputedStyle(el).overflowY)).toBe('hidden');
    const eqBox = (await equation.boundingBox())!;
    expect(eqBox.x + eqBox.width).toBeLessThanOrEqual(column.right + 0.5);

    // A narrow table keeps its own width and stays centered in the
    // Markdown's content box (JupyterLab pads its right side).
    const narrow = await cells
      .nth(6)
      .locator('.jp-RenderedMarkdown')
      .evaluate(el => {
        const r = el.getBoundingClientRect();
        const s = getComputedStyle(el);
        const left = r.left + parseFloat(s.paddingLeft);
        const right = r.right - parseFloat(s.paddingRight);
        const table = el.querySelector('table')!.getBoundingClientRect();
        const row = el.querySelector('tr')!.getBoundingClientRect();
        return {
          table: table.width,
          row: row.width,
          offset: table.left + table.width / 2 - (left + right) / 2,
        };
      });
    expect(narrow.row).toBeGreaterThan(0);
    expect(Math.abs(narrow.table - narrow.row)).toBeLessThan(2);
    expect(Math.abs(narrow.offset)).toBeLessThan(1);
    // Long text wraps rather than widening the Markdown.
    const markdown = cells.nth(2).locator('.journal-rendered').first();
    expect(await markdown.evaluate(el => el.scrollWidth - el.clientWidth)).toBeLessThanOrEqual(0);
  });
}

test("sanitizes an untrusted cell's HTML output: no script runs, event attributes go", async ({
  page,
}) => {
  const html =
    '<b>bold</b><img src="http://127.0.0.1:1/x.png" onerror="window.__pwned = 1">' +
    '<script>window.__pwned = 2</script>';
  const notebook = JSON.parse(readFileSync(join(ROOT_DIR, FILE), 'utf8')) as {
    cells: unknown[];
  };
  // Cell metadata says it is trusted, but the file has no signature from this
  // server, so the page doesn't trust it.
  notebook.cells.push({
    cell_type: 'code',
    id: 'h1',
    source: 'display(html)',
    execution_count: 2,
    metadata: { trusted: true, ...agent('executed') },
    outputs: [{ output_type: 'display_data', data: { 'text/html': html }, metadata: {} }],
  });
  writeFileSync(join(ROOT_DIR, FILE), JSON.stringify(notebook));

  await openWithToken(page);
  await sidebarItem(page, 'Journal e2e').click();
  const journal = page.getByRole('region', { name: `Journal of ${FILE}` });
  const cell = journal.getByRole('article').nth(3);
  await expect(cell).toContainText('bold');
  await expect(cell.locator('b')).toHaveCount(1);
  // The image stays, without its handler; the script is gone.
  const pic = cell.locator('img');
  await expect(pic).toHaveCount(1);
  expect(await pic.getAttribute('onerror')).toBeNull();
  await expect(cell.locator('script')).toHaveCount(0);
  // The image has failed to load (its error event has fired, so a handler would have run).
  await pic.evaluate(
    img =>
      new Promise<void>(done => {
        const i = img as HTMLImageElement;
        if (i.complete) done();
        else i.addEventListener('error', () => done());
      }),
  );
  expect(await page.evaluate(() => (window as { __pwned?: number }).__pwned)).toBeUndefined();
});

// Where a journal opens, and following it live (#816), with the real Fremont
// Bridge journal an agent kept: 29 cells, six sections.

/** Put the Fremont Bridge journal in the server's folder. */
function writeFremont() {
  writeFileSync(
    join(ROOT_DIR, FREMONT),
    readFileSync(new URL('./fixtures/journal/Fremont Bridge.ipynb', import.meta.url)),
  );
}

const journalOf = (page: Page) => page.getByRole('region', { name: `Journal of ${FREMONT}` });

async function openFremont(page: Page) {
  await openWithToken(page);
  await sidebarItem(page, 'Fremont Bridge').click();
  const journal = journalOf(page);
  await expect(journal).toBeVisible();
  await expect(journal.getByRole('article')).toHaveCount(29);
  return journal;
}

/** How far a cell's top is below the top of the journal's scroll area, in px. */
const topOf = (page: Page, id: string) =>
  page.evaluate((cell: string) => {
    const scroller = document.querySelector('.journal-scroll')!;
    const article = [...scroller.querySelectorAll<HTMLElement>('.journal-cell')].find(
      a => a.dataset.cellId === cell,
    )!;
    return article.getBoundingClientRect().top - scroller.getBoundingClientRect().top;
  }, id);

/** How far the scroll area is from its end, in px. */
const fromEnd = (page: Page) =>
  page.evaluate(() => {
    const s = document.querySelector('.journal-scroll')!;
    return s.scrollHeight - s.scrollTop - s.clientHeight;
  });

const scrollTop = (page: Page) =>
  page.evaluate(() => document.querySelector('.journal-scroll')!.scrollTop);

/**
 * Wait until the journal's content stops changing height: framed outputs
 * (the plots) load after the cells, and on a slow machine a scroll made
 * before they settle lands somewhere else.
 */
async function settled(page: Page) {
  let last = -1;
  await expect
    .poll(
      async () => {
        const h = await page.evaluate(
          () => document.querySelector('.journal-scroll')!.scrollHeight,
        );
        const same = h === last;
        last = h;
        return same;
      },
      { intervals: [500], timeout: 20_000 },
    )
    .toBe(true);
}

/** Scroll a cell to the top of the journal. */
const scrollToCell = (page: Page, id: string) =>
  page.evaluate((cell: string) => {
    document
      .querySelector(`.journal-cell[data-cell-id="${cell}"]`)!
      .scrollIntoView({ block: 'start' });
  }, id);

/** Another person in the same room: a second browser opening the journal. */
async function someoneElse(browser: Browser) {
  const context = await browser.newContext({
    baseURL: APP_URL,
    viewport: { width: 1280, height: 820 },
  });
  const page = await context.newPage();
  await openFremont(page);
  const note = async (text: string) => {
    const journal = journalOf(page);
    const before = await journal.getByRole('article').count();
    await journal.getByRole('textbox', { name: 'Write to the journal' }).fill(text);
    await journal.getByRole('button', { name: 'Add Note' }).click();
    await expect(journal.getByRole('article')).toHaveCount(before + 1);
  };
  return { note, close: () => context.close() };
}

test('opens a finished journal at its start, with no Follow button (#816)', async ({ page }) => {
  writeFremont();
  const journal = await openFremont(page);
  const question = journal.getByRole('heading', {
    name: 'Have bike commutes over the Fremont Bridge come back since 2019?',
  });
  await expect(question).toBeVisible();
  expect(await scrollTop(page)).toBe(0);
  const top = await question.evaluate(
    el =>
      el.getBoundingClientRect().top -
      document.querySelector('.journal-scroll')!.getBoundingClientRect().top,
  );
  expect(top).toBeLessThan(120);
  // The server writes the notebook's metadata a moment after it opens (the kernel
  // starting); that is not live work.
  await page.waitForTimeout(3000);
  await expect(journal.getByRole('button', { name: /Follow live/ })).toHaveCount(0);
});

test('reopens at the cell the reader left (#816)', async ({ page }) => {
  writeFremont();
  const journal = await openFremont(page);
  await settled(page);
  await scrollToCell(page, SECTION_4);
  await expect.poll(() => topOf(page, SECTION_4)).toBeLessThan(2);
  // Kept as they read, at most twice a second.
  await expect
    .poll(() => page.evaluate(() => localStorage.getItem('ganymede.journal.positions') ?? ''))
    .toContain(SECTION_4);

  // Leave for another file, and come back.
  await sidebarItem(page, 'Journal e2e').click();
  await expect(page.getByRole('region', { name: `Journal of ${FILE}` })).toBeVisible();
  await sidebarItem(page, 'Fremont Bridge').click();
  await expect(journal).toBeVisible();
  await expect(journal.getByRole('heading', { name: '4. Workdays and weekends' })).toBeInViewport();
  await expect.poll(async () => Math.abs(await topOf(page, SECTION_4))).toBeLessThan(4);
  // Nothing new since: no button.
  await expect(journal.getByRole('button', { name: /Follow live/ })).toHaveCount(0);
});

test('keeps the end in view while following, and says what is new once paused (#816)', async ({
  page,
  browser,
}) => {
  writeFremont();
  const journal = await openFremont(page);
  const other = await someoneElse(browser);
  try {
    // A change from someone else, read from the start: offered, not followed.
    await other.note('First note from elsewhere');
    const follow = journal.getByRole('button', { name: '1 new · Follow live' });
    await expect(follow).toBeVisible();
    expect(await scrollTop(page)).toBe(0);
    await follow.click();
    await expect.poll(() => fromEnd(page)).toBeLessThan(4);
    await expect(journal.getByRole('button', { name: /Follow live/ })).toHaveCount(0);

    // Following: more cells arrive, and the end stays in view.
    await other.note('Second note from elsewhere');
    await expect(journal.getByRole('article').last()).toContainText('Second note from elsewhere');
    await expect.poll(() => fromEnd(page)).toBeLessThan(4);
    await expect(journal.getByRole('article').last()).toBeInViewport();
    await expect(journal.getByRole('button', { name: /Follow live/ })).toHaveCount(0);

    // Scrolled up: paused, the place is kept and the count says what came.
    await page.locator('.journal-scroll').hover();
    await page.mouse.wheel(0, -1500);
    await expect.poll(() => fromEnd(page)).toBeGreaterThan(500);
    const held = await scrollTop(page);
    await other.note('Third note from elsewhere');
    await other.note('Fourth note from elsewhere');
    const count = journal.getByRole('button', { name: '2 new · Follow live' });
    await expect(count).toBeVisible();
    expect(Math.abs((await scrollTop(page)) - held)).toBeLessThan(4);
    await count.click();
    await expect.poll(() => fromEnd(page)).toBeLessThan(4);
    await expect(journal.getByRole('article').last()).toContainText('Fourth note from elsewhere');
    await expect(journal.getByRole('button', { name: /Follow live/ })).toHaveCount(0);
  } finally {
    await other.close();
  }
});

test('keeps the cell in view going to the notebook and back (#816)', async ({ page }) => {
  writeFremont();
  const journal = await openFremont(page);
  await settled(page);
  await scrollToCell(page, SECTION_4);
  await expect.poll(() => topOf(page, SECTION_4)).toBeLessThan(2);

  await journal.getByRole('button', { name: 'Open as Notebook' }).click();
  await expect(journal).toBeHidden();
  const heading = page.locator('.jp-Cell').filter({ hasText: '4. Workdays and weekends' });
  await expect(heading).toBeInViewport();
  await expect(heading).toHaveClass(/jp-mod-active/);
  // At the top of the notebook, as the journal had it.
  const near = () =>
    heading.evaluate(el => {
      const outer = el.closest('.jp-WindowedPanel-outer') ?? el.closest('.jp-Notebook')!;
      return el.getBoundingClientRect().top - outer.getBoundingClientRect().top;
    });
  // Under the toolbar, not further down the page.
  await expect.poll(async () => Math.abs(await near())).toBeLessThan(150);

  await page.getByRole('button', { name: 'More', exact: true }).click();
  await page.getByRole('menuitem', { name: 'View as Journal' }).click();
  await expect(journal).toBeVisible();
  await expect.poll(async () => Math.abs(await topOf(page, SECTION_4))).toBeLessThan(4);
  await expect(journal.getByRole('heading', { name: '4. Workdays and weekends' })).toBeInViewport();
});

test('names the view in the header, and switching from it keeps the cell (#819)', async ({
  page,
}) => {
  writeFremont();
  const journal = await openFremont(page);
  await settled(page);
  await scrollToCell(page, SECTION_4);
  await expect.poll(() => topOf(page, SECTION_4)).toBeLessThan(2);

  // The header names the mode; the other part switches, as the ⋯ item does.
  const view = page.getByRole('group', { name: 'View: Journal' });
  await expect(view.getByRole('button', { name: 'Notebook' })).toHaveAttribute(
    'aria-pressed',
    'false',
  );
  // Beside the title, not at the far end of the status line.
  const [titleBox, viewBox] = await Promise.all([
    page.locator('.toolbar .title-button').boundingBox(),
    view.boundingBox(),
  ]);
  expect(viewBox!.x - (titleBox!.x + titleBox!.width)).toBeLessThan(20);
  // With room in the toolbar the title shows whole: its box is not clipped.
  expect(
    await page.locator('.toolbar .title-button').evaluate(el => el.scrollWidth - el.clientWidth),
  ).toBeLessThanOrEqual(0);
  await view.getByRole('button', { name: 'Notebook' }).click();
  await expect(journal).toBeHidden();
  const heading = page.locator('.jp-Cell').filter({ hasText: '4. Workdays and weekends' });
  await expect(heading).toBeInViewport();
  await expect(heading).toHaveClass(/jp-mod-active/);

  await page
    .getByRole('group', { name: 'View: Notebook' })
    .getByRole('button', { name: 'Journal' })
    .click();
  await expect(journal).toBeVisible();
  await expect.poll(async () => Math.abs(await topOf(page, SECTION_4))).toBeLessThan(4);
  await expect(journal.getByRole('heading', { name: '4. Workdays and weekends' })).toBeInViewport();
});

test('fits the header control on a phone, which still switches (#819)', async ({ page }) => {
  await page.setViewportSize({ width: 375, height: 800 });
  await openWithToken(page);
  await page.getByRole('button', { name: 'Show Sidebar' }).click();
  await sidebarItem(page, 'Journal e2e').click();
  const journal = page.getByRole('region', { name: `Journal of ${FILE}` });
  await expect(journal).toBeVisible();

  const view = page.getByRole('group', { name: 'View: Journal' });
  await expect(view).toBeVisible();
  // The title and its status line still fit: no sideways scroll.
  expect(
    await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth),
  ).toBeLessThanOrEqual(0);
  // And they show whole, as they do without the control: neither the title
  // nor the visible status line is clipped to its box.
  await waitForReady(page);
  const title = page.locator('.toolbar .title');
  await expect(title).toHaveText('Journal e2e');
  const status = page.locator('.toolbar .status-text');
  await expect(status).toContainText('Runs');
  for (const part of [page.locator('.toolbar .title-button'), status]) {
    const clipped = await part.evaluate(
      n => n.scrollWidth - n.clientWidth > 1 || n.scrollHeight - n.clientHeight > 1,
    );
    expect(clipped).toBe(false);
  }
  // A touch screen: targets of 44px, and the box ends at its buttons, which
  // share its width.
  for (const name of ['Notebook', 'Journal']) {
    const box = await view.getByRole('button', { name }).boundingBox();
    expect(box!.height).toBeGreaterThanOrEqual(44);
    expect(box!.width).toBeGreaterThanOrEqual(44);
  }
  const switchBox = (await view.boundingBox())!;
  const [first, second] = await Promise.all([
    view.getByRole('button', { name: 'Notebook' }).boundingBox(),
    view.getByRole('button', { name: 'Journal' }).boundingBox(),
  ]);
  expect(first!.x - switchBox.x).toBeLessThanOrEqual(2);
  expect(switchBox.x + switchBox.width - (second!.x + second!.width)).toBeLessThanOrEqual(2);
  expect(first!.width + second!.width).toBeGreaterThanOrEqual(switchBox.width - 4);
  // Its row starts where the title and status text do, not at the 6px margin
  // the control has beside the title on a wider window (#830). (The status
  // line's own box is 5px wider on each side; the title is its text's edge.)
  const titleBox = (await title.boundingBox())!;
  expect(Math.abs(switchBox.x - titleBox.x)).toBeLessThanOrEqual(1);
  // In the journal view the control's own row grows the toolbar by its
  // 44px: 52 + 44, with no safe-top in a plain page, as the 52 below.
  expect((await page.locator('.toolbar').boundingBox())!.height).toBe(96);
  await view.getByRole('button', { name: 'Notebook' }).click();
  await expect(page.locator('.jp-Cell')).toHaveCount(3);
  // The notebook on a phone keeps its header height: the view is in ⋯.
  await expect(page.getByRole('group', { name: /^View/ })).toHaveCount(0);
  expect((await page.locator('.toolbar').boundingBox())!.height).toBe(52);
});

// Wider than the phone's 720px, on a touch screen: the control still fits
// the toolbar's fixed 52px, spanning the title and the status line.
test.describe('a touch screen wider than a phone', () => {
  test.use({ viewport: { width: 820, height: 1180 }, hasTouch: true });

  test('spans the header control over the title and its status line (#819)', async ({ page }) => {
    await openWithToken(page);
    await sidebarItem(page, 'Journal e2e').click();
    const journal = page.getByRole('region', { name: `Journal of ${FILE}` });
    await expect(journal).toBeVisible();
    // The notebook view, which keeps the header control at this width.
    await page
      .getByRole('group', { name: 'View: Journal' })
      .getByRole('button', { name: 'Notebook' })
      .click();
    await expect(journal).toBeHidden();
    await expect(page.locator('.jp-Cell')).toHaveCount(3);

    const view = page.getByRole('group', { name: 'View: Notebook' });
    await expect(view).toBeVisible();
    // A touch screen: targets of 44px.
    for (const name of ['Notebook', 'Journal']) {
      expect(
        (await view.getByRole('button', { name }).boundingBox())!.height,
      ).toBeGreaterThanOrEqual(44);
    }
    // The 'title mode' / 'status mode' grid: the control to the right of the
    // title, spanning it and the status line, which stays under the title.
    const [title, status, mode, toolbar] = await Promise.all([
      page.locator('.toolbar .title').boundingBox(),
      page.locator('.toolbar .status-line').boundingBox(),
      view.boundingBox(),
      page.locator('.toolbar').boundingBox(),
    ]);
    expect(mode!.x).toBeGreaterThanOrEqual(title!.x + title!.width);
    expect(status!.y).toBeGreaterThanOrEqual(title!.y + title!.height);
    expect(mode!.y).toBeLessThanOrEqual(title!.y);
    expect(mode!.y + mode!.height).toBeGreaterThanOrEqual(status!.y + status!.height);
    // The grid's own word for where the title and the status line sit.
    // Geometry alone can't pin this: auto-placement lands the same cells,
    // so the areas are asserted by name.
    await expect(page.locator('.toolbar .title')).toHaveCSS('grid-area', 'title');
    await expect(page.locator('.toolbar .status-line')).toHaveCSS('grid-area', 'status');
    // Inside the toolbar's fixed 52px, with nothing over the control.
    expect(toolbar!.height).toBe(52);
    expect(mode!.y + mode!.height).toBeLessThanOrEqual(toolbar!.y + toolbar!.height);
    expect(
      await page.evaluate(
        ({ x, y }) => {
          const hit = document.elementFromPoint(x, y);
          return !!hit?.closest('.mode-switch');
        },
        { x: mode!.x + mode!.width / 2, y: mode!.y + mode!.height / 2 },
      ),
    ).toBe(true);
  });
});

test('keeps a one-line wide cell its scrollbar room after the journal and back (#841)', async ({
  page,
}) => {
  const wide = 'Wide one-line e2e.ipynb';
  writeFileSync(
    join(ROOT_DIR, wide),
    JSON.stringify({
      nbformat: 4,
      nbformat_minor: 5,
      metadata: { kernelspec: { name: 'cdp-node', display_name: 'Node', language: 'typescript' } },
      cells: [
        {
          cell_type: 'code',
          id: 'w1',
          metadata: {},
          outputs: [],
          execution_count: null,
          source: `const long = ${'"abcdefghij" + '.repeat(40)}1;`,
        },
      ],
    }),
  );
  try {
    await openWithToken(page);
    await sidebarItem(page, 'Wide one-line e2e').click();
    const editor = page.locator('.jp-CodeCell .jp-InputArea-editor').first();
    await expect(editor).toBeVisible();
    const before = await editor.evaluate(el => el.getBoundingClientRect().height);

    // A basic notebook hides the header switch; More > View as Journal still opens it.
    await expect(page.getByRole('group', { name: /^View/ })).toHaveCount(0);
    await toolbarMenu(page, 'More', 'View as Journal');
    await expect(page.getByRole('region', { name: `Journal of ${wide}` })).toBeVisible();
    // Under the journal the notebook keeps its layout, out of sight and reach.
    const notebook = page.locator('.notebook-page');
    await expect(notebook).toBeHidden();
    expect(
      await notebook.evaluate(el => ({
        visibility: getComputedStyle(el).visibility,
        laidOut: el.getBoundingClientRect().height > 0,
        editorLaidOut: el.querySelector('.jp-InputArea-editor')!.getBoundingClientRect().height > 0,
      })),
    ).toEqual({ visibility: 'hidden', laidOut: true, editorLaidOut: true });
    // A click where the cell is lands in the journal, not the notebook.
    const box = (await editor.boundingBox())!;
    expect(
      await page.evaluate(
        ([x, y]) => {
          const hit = document.elementFromPoint(x!, y!);
          return {
            journal: !!hit?.closest('.journal'),
            notebook: !!hit?.closest('.notebook-page'),
          };
        },
        [box.x + box.width / 2, box.y + box.height / 2],
      ),
    ).toEqual({ journal: true, notebook: false });
    const content = page.locator('.jp-CodeCell .cm-content').first();
    await content.focus();
    expect(await content.evaluate(el => el.contains(document.activeElement))).toBe(false);

    await page
      .getByRole('group', { name: 'View: Journal' })
      .getByRole('button', { name: 'Notebook' })
      .click();
    await expect(editor).toBeVisible();
    // Returning to Notebook on a basic notebook hides the header switch again.
    await expect(page.getByRole('group', { name: /^View/ })).toHaveCount(0);
    expect(await editor.evaluate(el => el.getBoundingClientRect().height)).toBe(before);
  } finally {
    await removeFromServer(wide);
  }
});

test('recognizes metadata.ganymede.journal even with no agent cells yet', async ({ page }) => {
  const flagged = 'Flagged journal e2e.ipynb';
  writeFileSync(
    join(ROOT_DIR, flagged),
    JSON.stringify({
      nbformat: 4,
      nbformat_minor: 5,
      metadata: {
        ganymede: { journal: true },
        kernelspec: { name: 'cdp-node', display_name: 'Node', language: 'typescript' },
      },
      cells: [{ cell_type: 'markdown', id: 't1', metadata: {}, source: '# Fresh journal' }],
    }),
  );
  try {
    await openWithToken(page);
    await sidebarItem(page, 'Flagged journal e2e').click();
    const journal = page.getByRole('region', { name: `Journal of ${flagged}` });
    await expect(journal).toBeVisible();
    await page
      .getByRole('group', { name: 'View: Journal' })
      .getByRole('button', { name: 'Notebook' })
      .click();
    await expect(journal).toBeHidden();
    // Keeps the header switch and eyebrow in Notebook view because metadata.ganymede.journal is true.
    await expect(page.getByRole('group', { name: 'View: Notebook' })).toBeVisible();
    await expect(page.locator('.toolbar .title-eyebrow')).toHaveText(/^typescript$/i);
  } finally {
    await removeFromServer(flagged);
  }
});

for (const colorScheme of ['dark', 'light'] as const) {
  test(`styles moon-cream headings, orange eyebrow and quiet selection after switching to Notebook (${colorScheme}) (#897)`, async ({
    page,
  }) => {
    await page.emulateMedia({ colorScheme });
    await openWithToken(page);
    await sidebarItem(page, 'Journal e2e').click();
    const journal = page.getByRole('region', { name: `Journal of ${FILE}` });
    await expect(journal).toBeVisible();

    const expectedEyebrowColor = colorScheme === 'dark' ? 'rgb(251, 176, 100)' : 'rgb(146, 73, 0)';
    const expectedHeadingColor = colorScheme === 'dark' ? 'rgb(244, 233, 216)' : 'rgb(29, 29, 31)';
    const jEyebrow = journal.locator('.journal-eyebrow');
    await expect(jEyebrow).toHaveText(/^typescript · .+ · Kept with claude-code$/i);
    await expect(jEyebrow).toHaveCSS('color', expectedEyebrowColor);
    await expect(journal.locator('.journal-title')).toHaveCSS('color', expectedHeadingColor);
    await expect(journal.locator('.journal-rendered .jp-RenderedMarkdown h1')).toHaveCSS(
      'color',
      expectedHeadingColor,
    );

    // Switch from Journal to Notebook: headings keep the theme's heading color,
    // toolbar eyebrow uses accent text, and cell 1 is selected quietly without
    // the 2px focus ring until keyboard navigation or editing occurs.
    await page
      .getByRole('group', { name: 'View: Journal' })
      .getByRole('button', { name: 'Notebook' })
      .click();
    const first = page.locator('.jp-Cell').first();
    await expect(first).toHaveClass(/jp-mod-active/);
    await expect(first.locator('.jp-MarkdownOutput h1')).toHaveCSS('color', expectedHeadingColor);
    const tEyebrow = page.locator('.toolbar .title-eyebrow');
    await expect(tEyebrow).toHaveText(/^typescript · .+ · Kept with claude-code$/i);
    await expect(tEyebrow).toHaveCSS('color', expectedEyebrowColor);
    await expect(first).toHaveCSS('box-shadow', 'none');
    expect(
      await page.evaluate(
        () =>
          !!document.activeElement?.closest('.jp-Cell') ||
          !!document.activeElement?.closest('.cm-editor'),
      ),
    ).toBe(false);

    // Tabbing from the toolbar into the notebook lands on the active cell in
    // command mode, showing the 2px accent focus ring.
    await tabTo(page, first);
    await expect
      .poll(() => first.evaluate(el => getComputedStyle(el).boxShadow))
      .toMatch(/0px 0px 0px 2px$/);
  });
}

// Open as Notebook is the reader's choice for that notebook; renaming the file
// moves the choice with it (#819), so it still opens as a notebook, not as the
// journal an agent's notebook opens as by default.
test('keeps the Open as Notebook choice through a rename', async ({ page }) => {
  const RENAMED = 'Journal renamed.ipynb';
  try {
    await openWithToken(page);
    await sidebarItem(page, 'Journal e2e').click();
    const journal = page.getByRole('region', { name: `Journal of ${FILE}` });
    await journal.getByRole('button', { name: 'Open as Notebook' }).click();
    await expect(page.locator('.jp-Cell')).toHaveCount(3);
    await expect(journal).toBeHidden();

    const title = page
      .locator('.toolbar')
      .getByRole('button', { name: 'Journal e2e', exact: true });
    await title.click();
    await page.keyboard.press('ControlOrMeta+A');
    await page.keyboard.type('Journal renamed');
    await page.keyboard.press('Enter');
    await expect(page).toHaveURL(/[?&]open=Journal(\+|%20)renamed\.ipynb/);
    await expect(page.locator('.jp-Cell')).toHaveCount(3);

    await expect(page.getByRole('region', { name: `Journal of ${RENAMED}` })).toBeHidden();

    // Away and back: the renamed file still opens as a notebook, where an
    // agent's notebook with no choice made opens as a journal.
    await sidebarItem(page, 'Galilean moons').click();
    await expect(page).toHaveURL(/Galilean/);
    await sidebarItem(page, 'Journal renamed').click();
    await expect(page).toHaveURL(/Journal(\+|%20)renamed/);
    await expect(page.locator('.jp-Cell')).toHaveCount(3);
    await expect(page.getByRole('region', { name: `Journal of ${RENAMED}` })).toBeHidden();
  } finally {
    await removeFromServer('Journal renamed.ipynb');
  }
});

/**
 * Lets the page's room sockets through to the server until `drop()` closes
 * them and refuses new ones; `restore()` lets the next reconnect succeed.
 */
async function controlRoomSockets(page: Page) {
  let down = false;
  const open = new Set<{ close(): Promise<void> | void }>();
  await page.routeWebSocket(/\/api\/collaboration\//, ws => {
    if (down) {
      void ws.close();
      return;
    }
    const server = ws.connectToServer();
    open.add(server);
    open.add(ws);
  });
  return {
    async drop() {
      down = true;
      for (const s of open) await s.close();
      open.clear();
    },
    restore() {
      down = false;
    },
  };
}

// The server goes away: the journal says it is reconnecting and is read-only
// (the composer and its buttons are disabled), then recovers when the room does.
test('goes read-only with Reconnecting… while the room is down, and recovers', async ({ page }) => {
  const sockets = await controlRoomSockets(page);
  await openWithToken(page);
  await sidebarItem(page, 'Journal e2e').click();
  const journal = page.getByRole('region', { name: `Journal of ${FILE}` });
  await expect(journal.getByRole('article')).toHaveCount(3);
  const field = journal.getByRole('textbox', { name: 'Write to the journal' });
  await expect(field).toBeEnabled();
  await expect(journal.getByText(/Reconnecting/)).toHaveCount(0);

  await sockets.drop();
  await expect(journal.getByText(/Reconnecting… The journal is read-only/)).toBeVisible();
  await expect(field).toBeDisabled();
  await expect(journal.getByRole('button', { name: 'Add Note' })).toBeDisabled();
  await expect(journal.getByRole('button', { name: 'Ask the agent' })).toBeDisabled();

  sockets.restore();
  await expect(journal.getByText(/Reconnecting/)).toHaveCount(0, { timeout: 60_000 });
  await expect(field).toBeEnabled();
  await field.fill('Back again');
  await journal.getByRole('button', { name: 'Add Note' }).click();
  await expect(journal.getByRole('article')).toHaveCount(4);
});

// The journal is a reading view: the toolbar's cell actions are off and the
// notebook's command keys do nothing to it.
test('disables the toolbar’s cell actions and ignores a, b and dd in the journal', async ({
  page,
}) => {
  await openWithToken(page);
  await sidebarItem(page, 'Journal e2e').click();
  const journal = page.getByRole('region', { name: `Journal of ${FILE}` });
  const cells = journal.getByRole('article');
  await expect(cells).toHaveCount(3);

  await expect(page.getByRole('button', { name: 'Run Cell', exact: true })).toBeDisabled();
  await page.getByRole('button', { name: 'More run actions', exact: true }).click();
  await expect(page.getByRole('menuitem', { name: 'Run All', exact: true })).toBeDisabled();
  await page.keyboard.press('Escape');
  await page.getByRole('button', { name: 'More', exact: true }).click();
  for (const item of ['Insert Code Cell', 'Insert Text Cell']) {
    await expect(page.getByRole('menuitem', { name: item, exact: true })).toBeDisabled();
  }
  for (const item of ['Code', 'Markdown', 'Raw']) {
    await expect(page.getByRole('menuitemradio', { name: item, exact: true })).toBeDisabled();
  }
  await page.keyboard.press('Escape');

  // Command keys, with a cell's text focused and with the page itself.
  await cells.nth(0).click();
  for (const keys of ['Escape', 'a', 'b', 'd', 'd']) await page.keyboard.press(keys);
  await page.keyboard.press('Escape');
  await page.keyboard.press('Shift+Enter');
  await expect(cells).toHaveCount(3);
  // Still three cells in the notebook too, and on disk.
  await journal.getByRole('button', { name: 'Open as Notebook' }).click();
  await expect(page.locator('.jp-Cell')).toHaveCount(3);
  await expect
    .poll(
      () =>
        (JSON.parse(readFileSync(join(ROOT_DIR, FILE), 'utf8')) as { cells: unknown[] }).cells
          .length,
    )
    .toBe(3);
});

// An agent holds the room through `ganymede mcp`, not through the page's
// awareness: while its session is open the status line and the line above the
// note box name it, and when it closes they say no agent is in the room.
test('names the agent in the room while its MCP session is open, then says none is', async ({
  page,
}) => {
  await openWithToken(page);
  await sidebarItem(page, 'Journal e2e').click();
  const journal = page.getByRole('region', { name: `Journal of ${FILE}` });
  await expect(journal.getByRole('article')).toHaveCount(3);
  await expect(journal.getByText(/^No agent is in the room\./)).toBeVisible({ timeout: 15_000 });

  const agent = await new McpClient('claude-code').connect();
  try {
    await agent.call('notebook_open', { path: FILE });
    await expect(journal.getByText('claude-code is in the room.')).toBeVisible({ timeout: 15_000 });
    await expect(journal.locator('.journal-status')).toContainText('In the room: ');
    await expect(journal.locator('.journal-status')).toContainText('claude-code');
  } finally {
    await agent.close();
  }
  await expect(journal.getByText(/^No agent is in the room\./)).toBeVisible({ timeout: 20_000 });
  await expect(journal.getByText('claude-code is in the room.')).toHaveCount(0);
  await expect(journal.locator('.journal-status')).toContainText('Only you are here');
});

// Ask the agent adds a request cell: its chip ends at saved; when an agent
// answers (the request's `answer` points at a reply cell), the chip reads
// answered and Go to reply brings the reply into view. The "saving…" state
// is too brief to catch against a real server: src/components/JournalView.test.tsx
// ("says saving, then saved", with a held save) covers it.
test('shows a request’s chip saved, then answered with Go to reply', async ({ page }) => {
  // Long cells between the request and the reply, so the reply starts off screen.
  const notebook = JSON.parse(readFileSync(join(ROOT_DIR, FILE), 'utf8')) as {
    cells: unknown[];
  };
  for (let i = 0; i < 12; i++) {
    notebook.cells.push({
      cell_type: 'markdown',
      id: `pad${i}`,
      source: `Padding ${i}\n\n${'line\n\n'.repeat(12)}`,
      metadata: agent('note'),
    });
  }
  writeFileSync(join(ROOT_DIR, FILE), JSON.stringify(notebook));

  await openWithToken(page);
  await sidebarItem(page, 'Journal e2e').click();
  const journal = page.getByRole('region', { name: `Journal of ${FILE}` });
  await expect(journal.getByRole('article')).toHaveCount(15);
  await journal.getByRole('textbox', { name: 'Write to the journal' }).fill('is it flat?');
  await journal.getByRole('button', { name: 'Ask the agent' }).click();
  const request = journal.getByRole('article').filter({ hasText: '@agent is it flat?' });
  await expect(request).toHaveCount(1);
  // saved is where the chip stays.
  await expect(request.locator('.journal-chip')).toHaveText('request · saved', { timeout: 15_000 });

  // A second client answers: a reply cell, and the request's answer points at it.
  const other = await new McpClient('claude-code').connect();
  try {
    await other.call('notebook_open', { path: FILE });
    const open = await other.call('notebook_requests', { path: FILE });
    const requestId = /@@request \{[^}]*"id":"([^"]+)"/.exec(open.text)?.[1];
    expect(requestId, open.text).toBeTruthy();
    const added = await other.call('cell_add', {
      path: FILE,
      source: 'It is flat after 2019.',
      cell_type: 'markdown',
      answers: requestId,
    });
    expect(added.isError, added.text).toBe(false);
  } finally {
    await other.close();
  }
  const goTo = request.getByRole('button', { name: /request · answered · Go to reply/ });
  await expect(goTo).toBeVisible({ timeout: 15_000 });
  const reply = journal.getByRole('article').filter({ hasText: 'It is flat after 2019.' });
  const inView = () =>
    reply.evaluate(el => {
      const r = el.getBoundingClientRect();
      const s = el.closest('.journal-scroll')!.getBoundingClientRect();
      return r.top >= s.top - 1 && r.bottom <= s.bottom + 1;
    });
  await journal.getByRole('article').first().scrollIntoViewIfNeeded();
  await journal.locator('.journal-scroll').evaluate(el => (el.scrollTop = 0));
  expect(await inView()).toBe(false);
  await goTo.click();
  await expect.poll(inView).toBe(true);
});
