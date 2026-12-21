// An agent in a notebook's room (#183, #780, #763): an MCP client on the
// server's `/mcp`, as `ganymede mcp` is, adds and runs cells while the page
// has the notebook open. Outputs and cells arrive live, the page's own edits
// and Cmd-S still work, the agent hears of the page's edits mid-turn, and
// `ganymede mcp watch` wakes on an @agent request.
import { spawn } from 'node:child_process';
import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { expect, test, type Page } from '@playwright/test';
import { GANYMEDE_BIN, GANYMEDE_URL, ROOT_DIR, TOKEN } from './env';
import { McpClient } from './mcp-client';
import { openNotebook, openWithToken, removeFromServer, sidebarItem, statusLine } from './helpers';

const PERSON = 'Ada Lovelace';
const FILE = 'Agent rooms e2e.ipynb';

const notebook = (journal: boolean) => ({
  nbformat: 4,
  nbformat_minor: 5,
  metadata: { kernelspec: { name: 'cdp-node', display_name: 'Node', language: 'typescript' } },
  cells: [
    {
      cell_type: 'code',
      id: 'c1',
      source: 'const base = 1;',
      execution_count: null,
      metadata: journal ? { ganymede: { agent: { by: 'claude-code', mode: 'note' } } } : {},
      outputs: [],
    },
    { cell_type: 'markdown', id: 'm1', source: 'A person’s note', metadata: {} },
  ],
});

test.beforeEach(() => {
  writeFileSync(join(ROOT_DIR, FILE), JSON.stringify(notebook(false)));
});

test.afterEach(async () => {
  await removeFromServer(FILE);
});

// The page on the server's own origin (as `ganymede serve --static-dir`
// serves it), with the name the Mac app would give it: the server credits an
// edit or request to the page's name only for a same-origin room
// (src/lib/room.ts, pageUserName). `name` null leaves `ganymedeUser` unset.
async function openServedAs(page: Page, name: string | null) {
  if (name !== null) {
    await page.addInitScript(n => {
      (window as unknown as { ganymedeUser: unknown }).ganymedeUser = { name: n };
    }, name);
  }
  await page.goto(`${GANYMEDE_URL}/?token=${TOKEN}`);
}

const saved = () =>
  (
    JSON.parse(readFileSync(join(ROOT_DIR, FILE), 'utf8')) as {
      cells: { source: string | string[] }[];
    }
  ).cells.map(c => [c.source].flat().join(''));

test('shows an agent’s cells and outputs live, saves with Cmd-S, and keeps both edits (#183)', async ({
  page,
}) => {
  await openWithToken(page);
  await openNotebook(page, FILE);
  await expect(page.locator('.jp-Cell')).toHaveCount(2);

  const agent = await new McpClient('claude-code').connect();
  try {
    await agent.call('notebook_open', { path: FILE });
    const ran = await agent.call('cell_run', { path: FILE, source: '6 * 7' });
    expect(ran.isError, ran.text).toBe(false);
    await agent.call('cell_add', { path: FILE, source: 'Agent says hi', cell_type: 'markdown' });

    // The cells and the run's output appear with no reload and no notice.
    await expect(page.locator('.jp-Cell')).toHaveCount(4, { timeout: 15_000 });
    await expect(
      page.locator('.jp-CodeCell').filter({ hasText: '6 * 7' }).locator('.jp-OutputArea-output'),
    ).toHaveText('42');
    await expect(page.locator('.jp-MarkdownCell', { hasText: 'Agent says hi' })).toBeVisible();
    await expect(page.getByRole('alert')).toBeHidden();
    await expect(statusLine(page)).not.toHaveAccessibleName(/^Locked/);

    // Meanwhile the person edits the first cell: Edited, then Cmd-S clears it.
    const editor = page.locator('.jp-CodeCell .cm-content').first();
    await editor.click();
    await page.keyboard.press('ControlOrMeta+End');
    await page.keyboard.type('\n// by a person');
    await expect(statusLine(page)).toHaveAccessibleName(/^Edited/);
    await page.keyboard.press('ControlOrMeta+s');
    await expect(statusLine(page)).not.toHaveAccessibleName(/^Edited/);
    await expect(statusLine(page)).toHaveAccessibleName(/^Saved/);
  } finally {
    await agent.close();
  }

  // Reopening shows both the person's edit and the agent's cells, and so does the file.
  await expect.poll(() => saved().join('\n')).toContain('// by a person');
  expect(saved()).toContain('6 * 7');
  expect(saved()).toContain('Agent says hi');
  await page.reload();
  // An agent wrote in it, so it opens as a journal; the notebook is one click away.
  await sidebarItem(page, 'Agent rooms e2e').click();
  await page
    .getByRole('region', { name: `Journal of ${FILE}` })
    .getByRole('button', { name: 'Open as Notebook' })
    .click();
  await expect(page.locator('.jp-Cell')).toHaveCount(4);
  await expect(page.locator('.jp-CodeCell .cm-content').first()).toContainText('// by a person');
  await expect(page.locator('.jp-MarkdownCell', { hasText: 'Agent says hi' })).toBeVisible();
  await expect(
    page.locator('.jp-CodeCell').filter({ hasText: '6 * 7' }).locator('.jp-OutputArea-output'),
  ).toHaveText('42');
});

// ganymede#780: a person's edit reaches the agent on its next call, as an
// `@@changed` line that names who made it, without a notebook_read of its own.
test('tells the agent of a person’s edit on its next call, naming the editor (#780)', async ({
  page,
}) => {
  await openServedAs(page, PERSON);
  await openNotebook(page, FILE);
  const agent = await new McpClient('claude-code').connect();
  try {
    await agent.call('notebook_open', { path: FILE });
    const before = await agent.call('notebook_read', { path: FILE });
    expect(before.text).not.toContain('@@changed');
    // Nothing changed yet: the next call has no @@changed line either.
    const quiet = await agent.call('cell_add', {
      path: FILE,
      source: 'first',
      cell_type: 'markdown',
    });
    expect(quiet.text).not.toContain('@@changed');

    const editor = page.locator('.jp-CodeCell .cm-content').first();
    await editor.click();
    await page.keyboard.press('ControlOrMeta+End');
    await page.keyboard.type('\n// edited while the agent worked');

    await expect
      .poll(
        async () =>
          (
            await agent.call('cell_add', {
              path: FILE,
              source: 'second',
              cell_type: 'markdown',
            })
          ).text,
        { timeout: 20_000 },
      )
      .toMatch(new RegExp(`@@changed .*cells changed by "${PERSON}" since your last read`));
  } finally {
    await agent.close();
  }
});

// ganymede#763: with the agent idle, `ganymede mcp watch` prints a line for a
// Markdown cell a person starts with @agent, in an open notebook.
test('wakes `ganymede mcp watch` on an @agent request from a person (#763)', async ({ page }) => {
  writeFileSync(join(ROOT_DIR, FILE), JSON.stringify(notebook(true)));
  const lines: string[] = [];
  const watch = spawn(
    GANYMEDE_BIN,
    ['mcp', 'watch', '--server', GANYMEDE_URL, '--token', TOKEN, '--every', '1', '--settle', '1'],
    { stdio: ['ignore', 'pipe', 'inherit'] },
  );
  let buffered = '';
  watch.stdout.on('data', (d: Buffer) => {
    buffered += d.toString();
    const parts = buffered.split('\n');
    buffered = parts.pop() ?? '';
    lines.push(...parts);
  });
  try {
    await openServedAs(page, PERSON);
    await sidebarItem(page, 'Agent rooms e2e').click();
    const journal = page.getByRole('region', { name: `Journal of ${FILE}` });
    await expect(journal).toBeVisible();
    // A note is no request: the watch prints nothing for it. The watch has no
    // startup line, so this is checked after the request below: the line for
    // the request proves the watch polled after the note, and it is the only one.
    await journal.getByRole('textbox', { name: 'Write to the journal' }).fill('just a note');
    await journal.getByRole('button', { name: 'Add Note' }).click();
    await expect(journal.getByRole('article')).toHaveCount(3);

    await journal
      .getByRole('textbox', { name: 'Write to the journal' })
      .fill('does dropping 2019 matter?');
    await journal.getByRole('button', { name: 'Ask the agent' }).click();
    await expect
      .poll(() => lines.join('\n'), { timeout: 30_000 })
      .toMatch(
        new RegExp(
          `Request from "${PERSON}" in "Agent rooms e2e\\.ipynb": "@agent does dropping 2019 matter\\?"\\. Answer it in the notebook with cell_add\\(`,
        ),
      );
    // Another settle and two more polls pass: still just the request's line.
    await new Promise(r => setTimeout(r, 3_000));
    expect(lines.filter(l => l.includes('just a note'))).toEqual([]);
    expect(lines).toHaveLength(1);
  } finally {
    watch.kill('SIGTERM');
  }
});
