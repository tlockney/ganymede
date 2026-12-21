// The extension in JupyterLab (ganymede-ui#1221): a cell on the real
// cdp-node kernel behind `ganymede serve` calls connectDevice(jupyter.comm)
// and JupyterLab answers through the extension, with a click-through
// prompt for the clipboard and JupyterLab dialogs for `ui.*`. Only the
// tab whose cell ran answers, and without the extension calls fail
// `unavailable`.
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { type BrowserContext, expect, type Page, test } from '@playwright/test';
import { KERNEL, ROOT_DIR, TOKEN, WITH_URL, WITHOUT_URL } from './env.ts';

// The kernel imports the device package's built remote module from this checkout.
const REMOTE = pathToFileURL(
  resolve(fileURLToPath(import.meta.url), '../../../device/dist/remote.js'),
).href;

const DIALOG = '.jp-GanymedeDevice-dialog';
/**
 * The notebook on show: other tabs' panels stay in the page, hidden with
 * `lm-mod-hidden` up to JupyterLab 4.6 and with `content-visibility: hidden`
 * from 4.7, whose dock panel hides that way by default.
 */
const PANEL = '.jp-NotebookPanel:not(.lm-mod-hidden):not([style*="content-visibility: hidden"])';

/** Records each clipboard write, and whether the page had user activation then. */
function recordCopies() {
  const clipboard = navigator.clipboard;
  const write = clipboard.writeText.bind(clipboard);
  const copies: { text: string; active: boolean | null }[] = [];
  (window as unknown as { copies: typeof copies }).copies = copies;
  clipboard.writeText = (text: string) => {
    const activation = (navigator as { userActivation?: { isActive: boolean } }).userActivation;
    copies.push({ text, active: activation ? activation.isActive : null });
    return write(text);
  };
}

let count = 0;

/** A new notebook on `base`'s server for the cdp-node kernel; returns its name. */
async function createNotebook(base: string): Promise<string> {
  const name = `device-${Date.now()}-${++count}.ipynb`;
  // Each notebook opens in a workspace named after it, so no tabs from
  // earlier tests are restored.
  const notebook = {
    cells: [
      {
        cell_type: 'code',
        execution_count: null,
        id: 'c1',
        metadata: {},
        outputs: [],
        source: '',
      },
    ],
    metadata: { kernelspec: { name: KERNEL, display_name: KERNEL, language: 'typescript' } },
    nbformat: 4,
    nbformat_minor: 5,
  };
  const res = await fetch(`${base}/api/contents/${name}?token=${TOKEN}`, {
    method: 'PUT',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ type: 'notebook', format: 'json', content: notebook }),
  });
  expect(res.ok).toBe(true);
  return name;
}

/** Opens `name` in JupyterLab in a workspace of its own, and waits for its kernel. */
async function open(
  page: Page,
  base: string,
  name: string,
  workspace = name.replace('.ipynb', ''),
) {
  await page.goto(`${base}/lab/workspaces/${workspace}/tree/${name}?token=${TOKEN}`);
  await expect(page.locator(`${PANEL} .jp-Cell`).first()).toBeVisible({
    timeout: 60_000,
  });
  await expect(page.locator(`${PANEL} [data-status="idle"]`).first()).toBeAttached({
    timeout: 60_000,
  });
}

/** Types `code` into the notebook's last cell and runs it. */
async function run(page: Page, code: string) {
  const cell = page.locator(`${PANEL} .jp-Cell`).last();
  await cell.locator('.cm-content').click();
  await page.keyboard.press('ControlOrMeta+a');
  await page.keyboard.insertText(code);
  await expect(cell.locator('.cm-content')).toHaveText(code);
  await page.keyboard.press('Shift+Enter');
}

const output = (page: Page, text: string | RegExp) =>
  page.locator(`${PANEL} .jp-OutputArea-output`).filter({ hasText: text });

const cell = (tail: string) =>
  `const { connectDevice } = await import(${JSON.stringify(REMOTE)}); ` +
  `const device = await connectDevice(jupyter.comm); ${tail}`;

/** The kernel sessions for `name` on `base`'s server. */
async function sessions(base: string, name: string): Promise<{ kernel: { id: string } }[]> {
  const all = await (await fetch(`${base}/api/sessions?token=${TOKEN}`)).json();
  return all.filter((s: { path: string }) => s.path === name);
}

async function grantClipboard(context: BrowserContext, browserName: string) {
  // WebKit has no clipboard permissions to grant; a write needs only the click.
  if (browserName === 'chromium') {
    await context.grantPermissions(['clipboard-read', 'clipboard-write'], { origin: WITH_URL });
  }
}

test('a cell reaches the clipboard, ui.confirm and info() through the extension', async ({
  page,
  context,
  browserName,
}) => {
  await grantClipboard(context, browserName);
  await page.addInitScript(recordCopies);
  const name = await createNotebook(WITH_URL);
  await open(page, WITH_URL, name);
  await run(
    page,
    cell(
      'const info = await device.info(); ' +
        'await device.clipboard.writeText("from jupyterlab"); ' +
        'const ok = await device.ui.confirm("Go on?", { title: "Ganymede", okLabel: "Go" }); ' +
        '["result", ok, info.platform, info.screen.width > 0, typeof info.darkMode, ' +
        'device.has("ui.confirm"), device.has("location.current")].join(" ")',
    ),
  );

  // The click-through prompt names the notebook and previews the text.
  const prompt = page.locator(DIALOG).filter({ hasText: 'Copy to clipboard' });
  await expect(prompt).toContainText(`A cell in ${name} asks to use this device.`, {
    timeout: 60_000,
  });
  await expect(prompt.locator('.jp-GanymedeDevice-preview')).toHaveText('“from jupyterlab”');
  await prompt.getByRole('button', { name: 'Copy to clipboard' }).click();

  const confirm = page.locator(DIALOG).filter({ hasText: 'Go on?' });
  await expect(confirm.locator('.jp-Dialog-header')).toHaveText('Ganymede');
  await confirm.getByRole('button', { name: 'Go' }).click();

  await expect(output(page, 'result true browser true boolean true false')).toBeVisible({
    timeout: 60_000,
  });
  await expect(page.locator(DIALOG)).toHaveCount(0);
  // The write ran inside the click, with user activation.
  const copies = await page.evaluate(() => (window as unknown as { copies: unknown[] }).copies);
  expect(copies).toEqual([{ text: 'from jupyterlab', active: true }]);
  if (browserName === 'chromium') {
    expect(await page.evaluate(() => navigator.clipboard.readText())).toBe('from jupyterlab');
  }
});

/** Every websocket frame `page` sends, as text, for checking which comms it opened. */
function framesSent(page: Page): string[] {
  const frames: string[] = [];
  page.on('websocket', ws =>
    ws.on('framesent', frame =>
      frames.push(
        typeof frame.payload === 'string' ? frame.payload : frame.payload.toString('latin1'),
      ),
    ),
  );
  return frames;
}

test('a second tab on the same kernel does not answer for the first', async ({ page, context }) => {
  const sent = framesSent(page);
  const name = await createNotebook(WITH_URL);
  await open(page, WITH_URL, name);
  const other = await context.newPage();
  const otherSent = framesSent(other);
  const otherReceived: string[] = [];
  other.on('websocket', ws =>
    ws.on('framereceived', frame =>
      otherReceived.push(
        typeof frame.payload === 'string' ? frame.payload : frame.payload.toString('latin1'),
      ),
    ),
  );
  await open(other, WITH_URL, name, `${name.replace('.ipynb', '')}-other`);
  // One kernel, two JupyterLab tabs connected to it.
  expect(await sessions(WITH_URL, name)).toHaveLength(1);

  await run(page, cell('await device.ui.alert("from the first tab"); "first done"'));
  const first = page.locator(DIALOG).filter({ hasText: 'from the first tab' });
  await expect(first).toBeVisible({ timeout: 60_000 });
  await expect(other.locator(DIALOG)).toHaveCount(0);
  await first.getByRole('button', { name: 'OK' }).click();
  await expect(output(page, 'first done')).toBeVisible({ timeout: 60_000 });

  // Both tabs got the kernel's announce; only the first opened a calls
  // comm back. The second sent nothing about it: no calls comm, and no
  // close of the announce either (JupyterLab closes a comm whose target
  // it doesn't know), so its extension had the target and turned the
  // announce away.
  expect(otherReceived.some(f => f.includes('"ganymede.device.v1"'))).toBe(true);
  expect(sent.some(f => f.includes('ganymede.device.v1.calls'))).toBe(true);
  expect(otherSent.filter(f => f.includes('comm_'))).toEqual([]);
  await expect(other.locator(DIALOG)).toHaveCount(0);
});

test('without the extension, calls fail unavailable', async ({ page }) => {
  const name = await createNotebook(WITHOUT_URL);
  await open(page, WITHOUT_URL, name);
  await run(
    page,
    cell(
      'const code = await device.clipboard.writeText("x").then(() => "answered", e => e.code); ' +
        '["result", code, device.has("info")].join(" ")',
    ),
  );
  await expect(output(page, 'result unavailable false')).toBeVisible({ timeout: 60_000 });
  await expect(page.locator(DIALOG)).toHaveCount(0);
});

test('alert, prompt, actionSheet and pickDate are JupyterLab dialogs', async ({ page }) => {
  const name = await createNotebook(WITH_URL);
  await open(page, WITH_URL, name);
  await run(
    page,
    cell(
      'const a = await device.ui.alert("Saved.", { title: "Done" }); ' +
        'const p = await device.ui.prompt("Name the run", { defaultValue: "baseline" }); ' +
        'const s = await device.ui.actionSheet("Export as", ["CSV", "Parquet"], { destructive: 1 }); ' +
        'const d = await device.ui.pickDate({ mode: "date", title: "Report from", value: new Date(2026, 0, 15) }); ' +
        'const none = await device.ui.prompt("Skip this"); ' +
        '["result", a === undefined, p, s, `${d.getFullYear()}-${d.getMonth() + 1}-${d.getDate()}`, none].join(" ")',
    ),
  );
  const alert = page.locator(DIALOG).filter({ hasText: 'Saved.' });
  await expect(alert.locator('.jp-Dialog-header')).toHaveText('Done', { timeout: 60_000 });
  await alert.getByRole('button', { name: 'OK' }).click();

  const prompt = page.locator(DIALOG).filter({ hasText: 'Name the run' });
  const input = prompt.locator('input');
  await expect(input).toHaveValue('baseline');
  await expect(input).toBeFocused();
  await input.fill('run-2');
  await input.press('Enter');

  const sheet = page.locator(DIALOG).filter({ hasText: 'Export as' });
  await expect(sheet.getByRole('button', { name: 'Parquet' })).toHaveClass(/jp-mod-warn/);
  await sheet.getByRole('button', { name: 'Parquet' }).click();

  const picker = page.locator(DIALOG).filter({ hasText: 'Report from' });
  await expect(picker.locator('input')).toHaveValue('2026-01-15');
  await picker.locator('input').fill('2026-02-03');
  await picker.getByRole('button', { name: 'OK' }).click();

  const skip = page.locator(DIALOG).filter({ hasText: 'Skip this' });
  await skip.getByRole('button', { name: 'Cancel' }).click();

  await expect(output(page, 'result true run-2 1 2026-2-3')).toBeVisible({ timeout: 60_000 });
  await expect(page.locator(DIALOG)).toHaveCount(0);
});

test('the prompt runs the call on Enter, and Dismiss cancels it', async ({
  page,
  context,
  browserName,
}) => {
  await grantClipboard(context, browserName);
  await page.addInitScript(recordCopies);
  const name = await createNotebook(WITH_URL);
  await open(page, WITH_URL, name);
  await run(
    page,
    cell(
      'await device.clipboard.writeText("by key"); ' +
        'const code = await device.clipboard.writeText("never").then(() => "copied", e => e.code); ' +
        '["result", code].join(" ")',
    ),
  );
  const byKey = page.locator(DIALOG).filter({ hasText: '“by key”' });
  await expect(byKey.getByRole('button', { name: 'Copy to clipboard' })).toBeFocused({
    timeout: 60_000,
  });
  await page.keyboard.press('Enter');
  const never = page.locator(DIALOG).filter({ hasText: '“never”' });
  await never.getByRole('button', { name: 'Dismiss' }).click();
  await expect(output(page, 'result cancelled')).toBeVisible({ timeout: 60_000 });
  const copies = await page.evaluate(() => (window as unknown as { copies: unknown[] }).copies);
  expect(copies).toEqual([{ text: 'by key', active: true }]);
});

// An interrupt aborts `jupyter.signal`, which cancels the call
// (docs/protocol.md, "Over a Jupyter comm"); the cancel takes the dialog down.
test('a cancelled call takes its dialog down', async ({ page }) => {
  const name = await createNotebook(WITH_URL);
  await open(page, WITH_URL, name);
  await run(
    page,
    cell('await device.ui.confirm("Wait for me?", { signal: jupyter.signal }); "not interrupted"'),
  );
  const confirm = page.locator(DIALOG).filter({ hasText: 'Wait for me?' });
  await expect(confirm).toBeVisible({ timeout: 60_000 });
  const [session] = await sessions(WITH_URL, name);
  const res = await fetch(`${WITH_URL}/api/kernels/${session.kernel.id}/interrupt?token=${TOKEN}`, {
    method: 'POST',
  });
  expect(res.ok).toBe(true);
  await expect(confirm).toHaveCount(0);
  await expect(page.locator(DIALOG)).toHaveCount(0);
  // The interrupt ends the cell itself too.
  await expect(output(page, 'Execution interrupted')).toBeVisible({ timeout: 60_000 });
});

// Every view of a notebook shares its kernel connection, which keeps one
// callback per comm target: closing a second view must leave the first
// answering (the views share one attachment).
test('closing a second view of the notebook leaves the first answering', async ({ page }) => {
  const name = await createNotebook(WITH_URL);
  await open(page, WITH_URL, name);
  await page.getByRole('menuitem', { name: 'File' }).click();
  await page.getByRole('menuitem', { name: 'New View for Notebook' }).click();
  await expect(page.locator(PANEL)).toHaveCount(2);
  // The new view is the current one; File > Close Tab closes it.
  await page.getByRole('menuitem', { name: 'File' }).click();
  await page.getByRole('menuitem', { name: /^Close Tab/ }).click();
  await expect(page.locator(PANEL)).toHaveCount(1);

  await run(
    page,
    cell('const ok = await device.ui.confirm("Still here?"); ["result", ok].join(" ")'),
  );
  const confirm = page.locator(DIALOG).filter({ hasText: 'Still here?' });
  await expect(confirm).toBeVisible({ timeout: 60_000 });
  await confirm.getByRole('button', { name: 'OK' }).click();
  await expect(output(page, 'result true')).toBeVisible({ timeout: 60_000 });
});

// JupyterLab shows one dialog at a time, queueing the rest. A call
// cancelled while its dialog shows must leave the queue cleanly, so the
// dialog queued behind it (here another notebook's) shows and answers,
// rather than every queued dialog answering cancel unseen.
test('a cancelled dialog lets the one queued behind it show', async ({ page }) => {
  const first = await createNotebook(WITH_URL);
  const second = await createNotebook(WITH_URL);
  const go = join(ROOT_DIR, `${second}.go`);
  await open(page, WITH_URL, first);
  // Open the second notebook beside it, from the file browser.
  await page.locator('.jp-DirListing-item', { hasText: second }).dblclick();
  await expect(page.locator(`${PANEL} .jp-Cell`).first()).toBeVisible({ timeout: 60_000 });
  await expect(page.locator(`${PANEL} [data-status="idle"]`).first()).toBeAttached({
    timeout: 60_000,
  });
  // The second asks once the test says so: after the first's dialog shows.
  await run(
    page,
    cell(
      'const { existsSync } = await import("node:fs"); ' +
        `while (!existsSync(${JSON.stringify(go)})) await new Promise(r => setTimeout(r, 100)); ` +
        'const asked = device.ui.confirm("Second?"); console.log("asked second"); ' +
        '["result", await asked].join(" ")',
    ),
  );
  await page.locator('.lm-DockPanel-tabBar .lm-TabBar-tab', { hasText: first }).click();
  await run(
    page,
    cell(
      'const code = await device.ui.confirm("First?", { signal: jupyter.signal })' +
        '.then(v => String(v), e => e.code); ["result", code].join(" ")',
    ),
  );
  const firstDialog = page.locator(DIALOG).filter({ hasText: 'First?' });
  const secondDialog = page.locator(DIALOG).filter({ hasText: 'Second?' });
  await expect(firstDialog).toBeVisible({ timeout: 60_000 });
  writeFileSync(go, '');
  // The second's call has reached the page, and its dialog waits in the queue.
  await expect(
    page.locator('.jp-OutputArea-output').filter({ hasText: 'asked second' }),
  ).toBeAttached({ timeout: 60_000 });
  await expect(secondDialog).toHaveCount(0);

  // Interrupting the first's kernel cancels its call; the second shows.
  const [session] = await sessions(WITH_URL, first);
  const res = await fetch(`${WITH_URL}/api/kernels/${session.kernel.id}/interrupt?token=${TOKEN}`, {
    method: 'POST',
  });
  expect(res.ok).toBe(true);
  await expect(firstDialog).toHaveCount(0);
  await expect(secondDialog).toBeVisible();
  await secondDialog.getByRole('button', { name: 'OK' }).click();
  await expect(page.locator(DIALOG)).toHaveCount(0);
  await page.locator('.lm-DockPanel-tabBar .lm-TabBar-tab', { hasText: second }).click();
  await expect(output(page, 'result true')).toBeVisible({ timeout: 60_000 });
});

// A call cancelled while its dialog still waits in JupyterLab's queue
// (behind another notebook's) must answer at once, not once the dialog
// ahead closes, and its dialog must never show afterwards.
test('a call cancelled while queued answers at once and never shows', async ({ page }) => {
  const first = await createNotebook(WITH_URL);
  const second = await createNotebook(WITH_URL);
  const go = join(ROOT_DIR, `${second}.go`);
  const done = join(ROOT_DIR, `${second}.done`);
  await open(page, WITH_URL, first);
  await page.locator('.jp-DirListing-item', { hasText: second }).dblclick();
  await expect(page.locator(`${PANEL} .jp-Cell`).first()).toBeVisible({ timeout: 60_000 });
  await expect(page.locator(`${PANEL} [data-status="idle"]`).first()).toBeAttached({
    timeout: 60_000,
  });
  // The second's call settles by writing its code to a file, which the
  // test reads while the first's dialog still shows.
  await run(
    page,
    cell(
      'const { existsSync, writeFileSync } = await import("node:fs"); ' +
        `while (!existsSync(${JSON.stringify(go)})) await new Promise(r => setTimeout(r, 100)); ` +
        'device.ui.confirm("Second?", { signal: jupyter.signal })' +
        `.then(v => writeFileSync(${JSON.stringify(done)}, String(v)), ` +
        `e => writeFileSync(${JSON.stringify(done)}, e.code)); ` +
        'console.log("asked second"); await new Promise(r => setTimeout(r, 60000));',
    ),
  );
  await page.locator('.lm-DockPanel-tabBar .lm-TabBar-tab', { hasText: first }).click();
  await run(page, cell('["result", await device.ui.confirm("First?")].join(" ")'));
  const firstDialog = page.locator(DIALOG).filter({ hasText: 'First?' });
  const secondDialog = page.locator(DIALOG).filter({ hasText: 'Second?' });
  await expect(firstDialog).toBeVisible({ timeout: 60_000 });
  writeFileSync(go, '');
  await expect(
    page.locator('.jp-OutputArea-output').filter({ hasText: 'asked second' }),
  ).toBeAttached({ timeout: 60_000 });
  await expect(secondDialog).toHaveCount(0);

  // Interrupting the second's kernel cancels its queued call.
  const [session] = await sessions(WITH_URL, second);
  const res = await fetch(`${WITH_URL}/api/kernels/${session.kernel.id}/interrupt?token=${TOKEN}`, {
    method: 'POST',
  });
  expect(res.ok).toBe(true);
  // It answers cancelled while the first's dialog still shows.
  await expect
    .poll(() => (existsSync(done) ? readFileSync(done, 'utf8') : ''), { timeout: 10_000 })
    .toBe('cancelled');
  await expect(firstDialog).toBeVisible();

  // Once the first is answered, the second's dialog never appears.
  await firstDialog.getByRole('button', { name: 'OK' }).click();
  await expect(output(page, 'result true')).toBeVisible({ timeout: 60_000 });
  await page.waitForTimeout(1500);
  await expect(page.locator(DIALOG)).toHaveCount(0);
});

test('a destructive confirm warns, and Enter answers false', async ({ page }) => {
  const name = await createNotebook(WITH_URL);
  await open(page, WITH_URL, name);
  await run(
    page,
    cell(
      'const ok = await device.ui.confirm("Delete it?", { okLabel: "Delete", destructive: true }); ' +
        '["result", ok].join(" ")',
    ),
  );
  const confirm = page.locator(DIALOG).filter({ hasText: 'Delete it?' });
  const del = confirm.getByRole('button', { name: 'Delete' });
  await expect(del).toHaveClass(/jp-mod-warn/, { timeout: 60_000 });
  // Cancel is the default button, so it has the focus and Enter takes it.
  await expect(confirm.getByRole('button', { name: 'Cancel' })).toBeFocused();
  await page.keyboard.press('Enter');
  await expect(output(page, 'result false')).toBeVisible({ timeout: 60_000 });
  await expect(page.locator(DIALOG)).toHaveCount(0);
});

test('pickDate keeps OK off until the date is given and in range', async ({ page }) => {
  const name = await createNotebook(WITH_URL);
  await open(page, WITH_URL, name);
  await run(
    page,
    cell(
      'const d = await device.ui.pickDate({ mode: "date", title: "Pick one", ' +
        'value: new Date(2026, 0, 15), min: new Date(2026, 0, 10), max: new Date(2026, 0, 20) }); ' +
        '["result", `${d.getFullYear()}-${d.getMonth() + 1}-${d.getDate()}`].join(" ")',
    ),
  );
  const picker = page.locator(DIALOG).filter({ hasText: 'Pick one' });
  const input = picker.locator('input');
  const ok = picker.getByRole('button', { name: 'OK' });
  await expect(input).toHaveValue('2026-01-15', { timeout: 60_000 });
  await expect(input).toHaveAttribute('min', '2026-01-10');
  await expect(input).toHaveAttribute('max', '2026-01-20');
  await expect(ok).toBeEnabled();
  // Past max, before min, and empty all block OK.
  await input.fill('2026-01-25');
  await expect(ok).toBeDisabled();
  await input.fill('2026-01-05');
  await expect(ok).toBeDisabled();
  await input.fill('');
  await expect(ok).toBeDisabled();
  await input.fill('2026-01-18');
  await expect(ok).toBeEnabled();
  await ok.click();
  await expect(output(page, 'result 2026-1-18')).toBeVisible({ timeout: 60_000 });
});

// The prompt runs the call on an Enter sent to the dialog itself, as
// JupyterLab's acceptDialog() does, but not on one that ends an IME
// composition.
test('the prompt runs on Enter at the dialog, not on a composing Enter', async ({
  page,
  context,
  browserName,
}) => {
  await grantClipboard(context, browserName);
  await page.addInitScript(recordCopies);
  const name = await createNotebook(WITH_URL);
  await open(page, WITH_URL, name);
  await run(
    page,
    cell(
      'const code = await device.clipboard.writeText("composing").then(() => "copied", e => e.code); ' +
        'await device.clipboard.writeText("at the dialog"); ' +
        '["result", code].join(" ")',
    ),
  );
  const composing = page.locator(DIALOG).filter({ hasText: '“composing”' });
  await expect(composing).toBeVisible({ timeout: 60_000 });
  // A composing Enter is ignored by the prompt; JupyterLab's dialog still
  // takes it as Enter and closes, so the call is dismissed, not run.
  await composing.evaluate(node =>
    node.dispatchEvent(
      new KeyboardEvent('keydown', {
        key: 'Enter',
        isComposing: true,
        bubbles: true,
        cancelable: true,
      }),
    ),
  );
  const atDialog = page.locator(DIALOG).filter({ hasText: '“at the dialog”' });
  await expect(atDialog).toBeVisible({ timeout: 60_000 });
  // Focus the dialog itself, so a real Enter's target is the dialog's node.
  await atDialog.evaluate(node => {
    (node as HTMLElement).tabIndex = -1;
    (node as HTMLElement).focus();
  });
  await expect(atDialog).toBeFocused();
  await page.keyboard.press('Enter');
  await expect(output(page, 'result cancelled')).toBeVisible({ timeout: 60_000 });
  const copies = await page.evaluate(() => (window as unknown as { copies: unknown[] }).copies);
  expect(copies).toEqual([{ text: 'at the dialog', active: true }]);
});
