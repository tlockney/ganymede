// The expanded Variables viewer (#1105) driven from the Variables view on
// cdp-kernel's Node kernel (#1202, checks moved from #399): Table, Tree and Raw
// views, column sorting, 50/100/250 paging, Copy, Refresh, Esc and Close;
// drilling in past the first page and coming back by the breadcrumb; and
// opening it from Focus breadcrumbs, a pinned row and the expression drawer;
// and cdp-kernel's rich values (a jupyter.table, HTML, a PNG) in Table and Raw.
// In a notebook that isn't trusted, Raw shows an HTML value sanitized in the app's
// own DOM, not in a frame, and an injected handler doesn't run (#1253).
// The dialog over a dimmed notebook in Light and Dark, closed by a click on
// the dimmed area but not by a selection dragged onto it, is here too; its
// size and phone layout are in variable-modal.spec.ts. Table and Tree text can
// be selected by a drag, without drilling in (#1264). By touch at iPad and
// iPhone widths, its controls are 44px targets and each works by tap.
import { expect, type Locator, type Page, test } from '@playwright/test';
import { copyFileSync } from 'node:fs';
import { APP_URL, ROOT_DIR } from './env';
import {
  openInspector,
  pageSize,
  pagerSettled,
  removeDataNotebook,
  roomBeforeScrollbar,
  row,
  runInLastCell,
  step,
  useDataNotebook,
} from './inspector-helpers';

const NOTEBOOK = 'Viewer.ipynb';
useDataNotebook(NOTEBOOK);

test.beforeEach(async ({ page }) => {
  await page.setViewportSize({ width: 1280, height: 800 });
});

/** Opens the viewer for a top-level variable from its row's ⤢ button. */
async function openViewer(page: Page, view: Locator, tree: Locator, name: string) {
  await row(tree, name).first().hover();
  const button = view.getByRole('button', { name: `Open ${name} in modal` }).first();
  await expect(button).toBeVisible();
  await button.click();
  await expect(page.getByRole('dialog', { name })).toBeVisible();
  // The dialog takes the name of the level shown, so later steps find it by role.
  return page.getByRole('dialog');
}

/**
 * The Table's actions column is its fixed parts (the cell's padding, each
 * button's margin, padding and border) plus 7.5em for the buttons' text
 * (#1258, #1314). Check that the room left in a row with both buttons is
 * 7.5em less their text, so every fixed part of the width is accounted for.
 */
async function expectActionsColumnSlack(row: Locator) {
  const { slack, expected, count } = await row
    .locator('td.variable-modal-cell-actions')
    .evaluate(td => {
      const cs = getComputedStyle(td);
      const content = td.clientWidth - parseFloat(cs.paddingLeft) - parseFloat(cs.paddingRight);
      const buttons = [...td.querySelectorAll('button')];
      let outer = 0;
      let text = 0;
      for (const b of buttons) {
        const bs = getComputedStyle(b);
        outer +=
          b.getBoundingClientRect().width + parseFloat(bs.marginLeft) + parseFloat(bs.marginRight);
        const range = document.createRange();
        range.selectNodeContents(b);
        text += range.getBoundingClientRect().width;
      }
      const th = td.closest('table')!.querySelector('th.variable-modal-col-actions')!;
      const em = parseFloat(getComputedStyle(th).fontSize);
      return { slack: content - outer, expected: 7.5 * em - text, count: buttons.length };
    });
  // The fixed parts counted above must be both buttons' (#1317).
  expect(count).toBe(2);
  // 3px: the buttons' 0.5px hairline borders draw as 1px at 1x in Chromium.
  expect(Math.abs(slack - expected), `slack ${slack} vs ${expected}`).toBeLessThanOrEqual(3);
}

const tableRows = (dialog: Locator) => dialog.locator('.variable-modal-table tbody tr');
const footer = (dialog: Locator) => dialog.locator('.variable-modal-footer');
const range = (dialog: Locator) => footer(dialog).locator('.variable-pager-range');

test('switches views, sorts and pages, copies, refreshes and closes', async ({
  page,
  context,
  browserName,
}) => {
  if (browserName === 'chromium') {
    await context.grantPermissions(['clipboard-read', 'clipboard-write'], { origin: APP_URL });
  }
  const { view, tree } = await openInspector(page, NOTEBOOK, 'ships');
  let dialog = await openViewer(page, view, tree, 'ships');
  const tableButton = dialog.getByRole('button', { name: 'Table', exact: true });
  await expect(tableButton).toHaveAttribute('aria-pressed', 'true');
  await expect(tableRows(dialog)).toHaveCount(100, { timeout: 30_000 });
  await expect(range(dialog)).toContainText('1–100 of 2,000');
  await expect(tableRows(dialog).first()).toContainText('s0000');

  // Page sizes 250, 50 and back to the default 100.
  const size = footer(dialog).getByRole('combobox', { name: 'Modal page size' });
  for (const n of ['250', '50', '100']) {
    await pageSize(footer(dialog), size, n, `1–${n} of 2,000`);
    await expect(tableRows(dialog)).toHaveCount(Number(n));
  }

  // Refresh reads the kernel again: a change the kernel makes after the viewer
  // opened shows. The timer is armed only now, with the viewer closed and
  // opened again around it, so the opening and the page-size fetches above
  // can't already see the change on a slow runner (#1257). Not yet changed
  // here, so a Refresh that does nothing can't pass.
  await page.keyboard.press('Escape');
  await expect(dialog).toHaveCount(0);
  await runInLastCell(page, "setTimeout(() => { ships[0].name = 'later'; }, 10000);");
  dialog = await openViewer(page, view, tree, 'ships');
  await expect(tableRows(dialog)).toHaveCount(100, { timeout: 30_000 });
  await expect(tableRows(dialog).first()).not.toContainText('later');
  await expect(async () => {
    await dialog.getByRole('button', { name: 'Refresh' }).click();
    await expect(tableRows(dialog).first()).toContainText('later', { timeout: 2_000 });
  }).toPass({ timeout: 30_000 });

  // Tree and Raw views; Copy says it copied.
  await dialog.getByRole('button', { name: 'Tree', exact: true }).click();
  await expect(dialog.getByRole('treegrid', { name: 'ships tree' })).toBeVisible();
  // Copy from Tree, which never visited Raw: the dialog fetches the full text itself and
  // shows "Copied" only once the clipboard write resolved, so this proves the write in each
  // engine (Chromium here, WebKit in the nightly run).
  const copyTree = dialog.getByRole('button', { name: 'Copy value of ships' });
  await copyTree.click();
  await expect(copyTree).toHaveText('Copied');
  // Playwright's WebKit can't grant clipboard reads; Chromium checks the text: the whole
  // value, not the summary, and without terminal escapes.
  if (browserName === 'chromium') {
    const copied = await page.evaluate(() => navigator.clipboard.readText());
    expect(copied).toContain('s0001');
    expect(copied).not.toContain('\u001b');
  }
  // A row's Copy (#1304): ships[0] is an object. Its one-line summary is `{id: 0, name: "later"}`
  // (double quotes), the fetched util.inspect text `{ id: 0, name: 'later' }` (single quotes),
  // so only the fetched text has `name: 'later'`. The clipboard is cleared first so a write that
  // never happens can't pass on the main Copy's text (the whole `ships`, which holds `id: 1`).
  // Tree, then Table.
  const copyElement = async (): Promise<void> => {
    const row = dialog.getByRole('button', { name: 'Copy value of 0', exact: true });
    // The Tree row's "Copied" lasts 1.5 s and the Table row shares its key: wait it out.
    await expect(row).toHaveText('Copy', { timeout: 5_000 });
    if (browserName === 'chromium') {
      await page.evaluate(() => navigator.clipboard.writeText(''));
    }
    await row.click();
    await expect(row).toHaveText('Copied');
    if (browserName === 'chromium') {
      const copied = await page.evaluate(() => navigator.clipboard.readText());
      expect(copied).toContain("name: 'later'");
      expect(copied).not.toContain('id: 1');
      expect(copied).not.toContain('\u001b');
    }
  };
  await copyElement();
  await dialog.getByRole('button', { name: 'Table', exact: true }).click();
  await expect(tableRows(dialog).first()).toContainText('later');
  await copyElement();
  await dialog.getByRole('button', { name: 'Tree', exact: true }).click();
  await expect(dialog.getByRole('treegrid', { name: 'ships tree' })).toBeVisible();
  await dialog.getByRole('button', { name: 'Raw', exact: true }).click();
  await expect(dialog.getByRole('button', { name: 'Raw', exact: true })).toHaveAttribute(
    'aria-pressed',
    'true',
  );
  const copyRaw = dialog.getByRole('button', { name: 'Copy raw text' });
  await copyRaw.click();
  await expect(copyRaw).toHaveText('Copied');
  // Playwright's WebKit can't grant clipboard reads; Chromium checks the text.
  if (browserName === 'chromium') {
    await expect.poll(() => page.evaluate(() => navigator.clipboard.readText())).toContain('s0001');
  }

  // Esc closes it; Close does too.
  await page.keyboard.press('Escape');
  await expect(dialog).toHaveCount(0);
  const again = await openViewer(page, view, tree, 'flights');
  await again.getByRole('button', { name: 'Close' }).click();
  await expect(again).toHaveCount(0);

  // The sidebar row's Copy (#1336): ships[0] is an object, so its row shows a summary
  // (`{id: 0, name: "later"}`, double quotes) and Copy writes the fetched text
  // (`{ id: 0, name: 'later' }`, single quotes). The clipboard is cleared first so a write that
  // never happens can't pass on an earlier Copy's text.
  await view.getByRole('button', { name: 'Expand ships' }).click();
  const sidebarRow = view.getByRole('button', { name: 'Copy value of 0', exact: true });
  await row(tree, '0').first().hover();
  await expect(sidebarRow).toBeVisible();
  if (browserName === 'chromium') {
    await page.evaluate(() => navigator.clipboard.writeText(''));
  }
  await sidebarRow.click();
  await expect(sidebarRow).toHaveText('✓');
  if (browserName === 'chromium') {
    const copied = await page.evaluate(() => navigator.clipboard.readText());
    expect(copied).toContain("name: 'later'");
    expect(copied).not.toContain('id: 1');
    expect(copied).not.toContain('\u001b');
  }
});

test('sorts a Map by its columns', async ({ page }) => {
  const { view, tree } = await openInspector(page, NOTEBOOK, 'flights');
  const dialog = await openViewer(page, view, tree, 'flights');
  await expect(tableRows(dialog)).toHaveCount(100, { timeout: 30_000 });
  const keyHeader = dialog.locator('th.variable-modal-col-key');
  const valueHeader = dialog.locator('th.variable-modal-col-value');
  const firstKey = tableRows(dialog).first();

  // flights is inserted from f150 round to f149, with its values scattered
  // over 0…299 (Viewer.ipynb), so the natural order and each of the four sorts
  // start on a different row: each check below fails if that sort didn't run,
  // whatever aria-sort says (#1257).
  await expect(firstKey).toContainText('f150');
  await keyHeader.getByRole('button').click();
  await expect(keyHeader).toHaveAttribute('aria-sort', 'ascending');
  await expect(firstKey).toContainText('f000');
  await keyHeader.getByRole('button').click();
  await expect(keyHeader).toHaveAttribute('aria-sort', 'descending');
  await expect(firstKey).toContainText('f299');

  await valueHeader.getByRole('button').click();
  await expect(valueHeader).toHaveAttribute('aria-sort', 'ascending');
  await expect(keyHeader).toHaveAttribute('aria-sort', 'none');
  await expect(firstKey).toContainText('f257');
  await valueHeader.getByRole('button').click();
  await expect(valueHeader).toHaveAttribute('aria-sort', 'descending');
  await expect(firstKey).toContainText('f214');
  // A third click goes back to the natural (insertion) order.
  await valueHeader.getByRole('button').click();
  await expect(valueHeader).toHaveAttribute('aria-sort', 'none');
  await expect(firstKey).toContainText('f150');
});

test('drills in past the first page and comes back to it', async ({ page }) => {
  const { view, tree } = await openInspector(page, NOTEBOOK, 'ships');
  const dialog = await openViewer(page, view, tree, 'ships');
  await expect(tableRows(dialog)).toHaveCount(100, { timeout: 30_000 });
  await dialog.getByRole('searchbox', { name: 'Filter ships' }).fill('1');
  await expect(range(dialog)).toContainText('of 1,271');
  const sort = dialog.getByRole('combobox', { name: 'Sort ships' });
  await sort.selectOption('key:desc');
  await expect(tableRows(dialog).first()).toContainText('s1999');

  // To items 1,001–1,100 of the filtered, sorted list, then scroll down.
  for (let p = 2; p <= 11; p++) {
    await step(footer(dialog), 'Next page of ships', `${p}/13`);
  }
  await expect(range(dialog)).toContainText('1,001–1,100 of 1,271');
  const firstOnPage = (await tableRows(dialog).first().textContent()) ?? '';
  const wrap = dialog.locator('.variable-modal-table-wrap');
  await wrap.evaluate(el => {
    el.scrollTop = 600;
  });
  const scrolled = await wrap.evaluate(el => el.scrollTop);
  expect(scrolled).toBeGreaterThan(0);

  // Drill in on the row in the middle of the scrolled view (clear of the sticky
  // header and footer, so the click isn't intercepted and doesn't scroll).
  const middle = await wrap.evaluate(el => {
    const box = el.getBoundingClientRect();
    const hit = document.elementFromPoint(box.left + box.width / 2, box.top + box.height / 2);
    const tr = hit?.closest('tbody tr');
    return tr ? [...tr.parentElement!.children].indexOf(tr) : -1;
  });
  expect(middle).toBeGreaterThan(0);
  const target = tableRows(dialog).nth(middle);
  // The row's Drill in button fits inside the actions cell's content box,
  // whatever the fonts (#1258): past it, the cell's ellipsis covers the button
  // and takes its clicks. Check what is visible at both of its ends, naming
  // what is there instead, then click.
  const drill = target.getByRole('button', { name: /^Drill into / });
  const hits = await drill.evaluate(el => {
    const box = el.getBoundingClientRect();
    const y = box.top + box.height / 2;
    return [box.left + 1, box.right - 1].map(x => {
      const hit = document.elementFromPoint(x, y);
      if (!hit) return 'nothing';
      return hit === el ? 'button' : `${hit.tagName}.${hit.getAttribute('class') ?? ''}`;
    });
  });
  expect(hits).toEqual(['button', 'button']);
  // macOS and iPadOS overlay scrollbars take no layout space: they lie over the
  // table's right edge and take the clicks there (#1314). Keep the button clear
  // of the widest one (16px) inside the scroller's padding box.
  expect(await roomBeforeScrollbar(drill)).toBeGreaterThanOrEqual(16);
  await expectActionsColumnSlack(target);
  await drill.click({ timeout: 5000 });
  const crumbs = dialog.getByRole('navigation', { name: 'Variable path' });
  const back = crumbs.getByRole('button').first();
  await expect(back).toHaveText('ships · 1,001–1,100');

  // Back: same page, view, filter, sort and scroll position.
  await back.click();
  await expect(crumbs).toHaveCount(0);
  await expect(range(dialog)).toContainText('1,001–1,100 of 1,271');
  await expect(tableRows(dialog).first()).toHaveText(firstOnPage);
  await expect(dialog.getByRole('button', { name: 'Table', exact: true })).toHaveAttribute(
    'aria-pressed',
    'true',
  );
  await expect(dialog.getByRole('searchbox', { name: 'Filter ships' })).toHaveValue('1');
  await expect(sort).toHaveValue('key:desc');
  await expect.poll(() => wrap.evaluate(el => el.scrollTop)).toBe(scrolled);

  // From the Tree view, the breadcrumb comes back to Tree, not the default Table.
  const treeButton = dialog.getByRole('button', { name: 'Tree', exact: true });
  await treeButton.click();
  const treeView = dialog.getByRole('treegrid', { name: 'ships tree' });
  const treeDrill = treeView.getByRole('button', { name: /^Drill into / }).first();
  // The Tree rows' buttons stay clear of an overlay scrollbar too (#1314).
  await treeDrill.hover();
  // The actions end the row (the value before them takes the free space), so
  // the room measured is the row's own right edge.
  const rowEnd = await treeDrill.evaluate(el => {
    const row = el.closest('.variable-row')!;
    const actions = el.closest('.variable-actions')!;
    return (
      row.getBoundingClientRect().right -
      parseFloat(getComputedStyle(row).paddingRight) -
      actions.getBoundingClientRect().right
    );
  });
  expect(Math.abs(rowEnd)).toBeLessThanOrEqual(1);
  expect(await roomBeforeScrollbar(treeDrill)).toBeGreaterThanOrEqual(16);
  await treeDrill.click();
  await expect(back).toHaveText('ships · 1,001–1,100');
  await back.click();
  await expect(crumbs).toHaveCount(0);
  await expect(treeButton).toHaveAttribute('aria-pressed', 'true');
  await expect(treeView).toBeVisible();
});

test("shows cdp-kernel's rich values in Table and Raw", async ({ page }) => {
  const { view, tree } = await openInspector(page, NOTEBOOK, 'crew');
  const title = await page.title();

  // A jupyter.table value opens in the interactive Table view once its rich
  // bundle arrives.
  const crew = await openViewer(page, view, tree, 'crew');
  const tableButton = crew.getByRole('button', { name: 'Table', exact: true });
  await expect(tableButton).toHaveAttribute('aria-pressed', 'true', { timeout: 30_000 });
  await expect(crew.locator('.expanded-table-host')).toContainText('Europa', { timeout: 30_000 });
  await page.keyboard.press('Escape');

  // HTML shows in Raw inside a sandboxed frame that can't reach the app.
  const note = await openViewer(page, view, tree, 'note');
  await expect(note.locator('.variable-modal-raw-kind')).toHaveText('HTML');
  const frame = note.locator('iframe.gn-OutputFrame');
  await expect(frame).toHaveAttribute('sandbox', /allow-scripts/);
  await expect(frame).not.toHaveAttribute('sandbox', /allow-same-origin/);
  await expect(frame.contentFrame().locator('#bold')).toHaveText('bold');
  // The image loads from `x`, fails and runs its handler, which the sandbox keeps
  // from reaching the app: wait for that error, then sample the title for 1.5 s,
  // so the check can't run before the handler had its chance (#1257).
  await expect
    .poll(() =>
      frame
        .contentFrame()
        .locator('img')
        .evaluate((el: HTMLImageElement) => el.complete && el.naturalWidth === 0),
    )
    .toBe(true);
  for (let i = 0; i < 15; i++) {
    expect(await page.title()).toBe(title);
    await page.waitForTimeout(100);
  }
  await page.keyboard.press('Escape');

  // A PNG shows in Raw as a base64 image.
  const dot = await openViewer(page, view, tree, 'dot');
  await expect(dot.locator('.variable-modal-raw-kind')).toHaveText('Image');
  const img = dot.getByRole('img', { name: 'dot' });
  await expect(img).toHaveAttribute('src', /^data:image\/png;base64,iVBOR/);
  await expect.poll(() => img.evaluate((el: HTMLImageElement) => el.naturalWidth)).toBe(1);
});

test('shows HTML sanitized, with no frame, in an untrusted notebook (#1253)', async ({ page }) => {
  // Only the cell that defines `note` runs, so the other cell's saved output
  // (a `display_data` HTML output, which the server counts as unsafe, so autosave
  // doesn't sign the file) leaves the notebook untrusted.
  const untrusted = 'Viewer-untrusted.ipynb';
  copyFileSync(new URL(`./data/${untrusted}`, import.meta.url), `${ROOT_DIR}/${untrusted}`);
  try {
    const { view, tree } = await openInspector(page, untrusted, 'note', 0);
    await expect(page.getByTitle('Trust Notebook')).toBeAttached();
    const title = await page.title();

    const note = await openViewer(page, view, tree, 'note');
    await expect(note.locator('.variable-modal-raw-kind')).toHaveText('HTML');
    const html = note.locator('.variable-modal-html-sanitized');
    // The sanitizer renames `id` to `data-jupyter-id`, so the bold text is found by its tag.
    const bold = html.locator('b');
    await expect(bold).toHaveText('bold');
    await expect(bold).toHaveAttribute('data-jupyter-id', 'bold');
    // The trusted path's frame is absent, and the HTML is in the app's own DOM.
    await expect(note.locator('iframe')).toHaveCount(0);
    // The <script> element is stripped.
    await expect(html.locator('script')).toHaveCount(0);
    // The handler is gone from the markup. The image still loads from `x`, fails and would
    // have run it: wait for that error, then sample the title for 1.5 s. Neither the
    // handler nor the script changed it.
    const broken = html.locator('img');
    await expect(broken).toHaveCount(1);
    await expect(broken).not.toHaveAttribute('onerror', /.*/);
    await expect
      .poll(() => broken.evaluate((el: HTMLImageElement) => el.complete && el.naturalWidth === 0))
      .toBe(true);
    for (let i = 0; i < 15; i++) {
      expect(await page.title()).toBe(title);
      await page.waitForTimeout(100);
    }
    // Still untrusted after all of that: the viewer never switched to the frame.
    await expect(page.getByTitle('Trust Notebook')).toBeAttached();
  } finally {
    await removeDataNotebook(untrusted);
  }
});

test('opens from Focus breadcrumbs, a pinned row and the expression drawer', async ({ page }) => {
  const { view, tree } = await openInspector(page, NOTEBOOK, 'flights');

  // Focus breadcrumbs.
  await row(tree, 'flights').first().hover();
  await view.getByRole('button', { name: 'Focus flights' }).first().click();
  const crumbs = view.getByRole('navigation', { name: 'Focused variable path' });
  await crumbs.getByRole('button', { name: 'Open flights in modal' }).click();
  const flights = page.getByRole('dialog', { name: 'flights' });
  await expect(flights).toBeVisible();
  await expect(flights.locator('.variable-badge').first()).toContainText('300');
  await page.keyboard.press('Escape');
  await crumbs.getByRole('button', { name: 'Globals' }).click();

  // The expression drawer's header.
  const expr = 'ships.slice(0, 3)';
  const input = view.getByRole('textbox', { name: 'Read-only expression' });
  await input.fill(expr);
  await input.press('Enter');
  const evalSection = view.getByRole('region', { name: 'Read-only expression inspector' });
  await expect(evalSection.getByRole('treegrid', { name: 'Expression result' })).toBeVisible({
    timeout: 30_000,
  });
  await evalSection
    .getByRole('button', { name: `Open ${expr} in modal` })
    .first()
    .click();
  const fromDrawer = page.getByRole('dialog', { name: expr });
  await expect(fromDrawer).toBeVisible();
  await expect(tableRows(fromDrawer)).toHaveCount(3, { timeout: 30_000 });
  await page.keyboard.press('Escape');

  // A pinned row.
  await evalSection.getByRole('button', { name: `Pin ${expr}` }).click();
  const pinned = view.getByRole('region', { name: 'Pinned expressions' });
  await row(pinned, expr).first().hover();
  await pinned
    .getByRole('button', { name: `Open ${expr} in modal` })
    .first()
    .click();
  const fromPin = page.getByRole('dialog', { name: expr });
  await expect(fromPin).toBeVisible();
  await expect(tableRows(fromPin)).toHaveCount(3, { timeout: 30_000 });
});

test('opens a large array as a dialog over a dimmed notebook, in Light and Dark', async ({
  page,
}) => {
  const { view, tree } = await openInspector(page, NOTEBOOK, 'ships');
  const backgrounds: string[] = [];
  for (const colorScheme of ['light', 'dark'] as const) {
    await page.emulateMedia({ colorScheme });
    // The ⤢ button; the Mac's right-click › Open in Modal is an XCUITest line.
    const dialog = await openViewer(page, view, tree, 'ships');
    await expect(range(dialog)).toContainText('of 2,000');

    // Inset from the 1280×800 window by at least 24px on every side, centered.
    const box = (await dialog.boundingBox())!;
    expect(box.x).toBeGreaterThanOrEqual(24);
    expect(box.y).toBeGreaterThanOrEqual(24);
    expect(1280 - box.x - box.width).toBeGreaterThanOrEqual(24);
    expect(800 - box.y - box.height).toBeGreaterThanOrEqual(24);
    expect(Math.abs(box.x - (1280 - box.x - box.width))).toBeLessThanOrEqual(1);

    // Around the dialog, the notebook is dimmed by the backdrop; the dialog
    // itself is opaque, in the theme's own colors.
    const look = await page.evaluate(() => {
      const alpha = (color: string) => {
        const parts = color.match(/[\d.]+/g)!.map(Number);
        return parts.length === 4 ? parts[3] : 1;
      };
      const corner = document.elementFromPoint(5, 5)!;
      const dialog = document.querySelector('.variable-modal')!;
      const dialogBg = getComputedStyle(dialog).backgroundColor;
      return {
        backdrop: corner.classList.contains('variable-modal-backdrop'),
        dim: alpha(getComputedStyle(corner).backgroundColor),
        dialogBg,
        opaque: alpha(dialogBg),
      };
    });
    expect(look.backdrop).toBe(true);
    expect(look.dim).toBeGreaterThan(0);
    expect(look.dim).toBeLessThan(1);
    expect(look.opaque).toBe(1);
    backgrounds.push(look.dialogBg);

    // A text selection started in Raw's text and dragged out onto the backdrop
    // leaves the dialog open: the mouseup there is no click on the backdrop.
    await dialog.getByRole('button', { name: 'Raw' }).click();
    const text = dialog.locator('.variable-modal-raw-pre');
    await expect(text).toContainText('s0000');
    const from = (await text.boundingBox())!;
    await page.mouse.move(from.x + 4, from.y + 8);
    await page.mouse.down();
    await page.mouse.move(from.x + 120, from.y + 40, { steps: 4 });
    expect(await page.evaluate(() => String(window.getSelection()))).toContain('id');
    await page.mouse.move(5, 5, { steps: 8 });
    await page.mouse.up();
    await expect(dialog).toBeVisible();

    // A click on the dimmed area closes it.
    await page.mouse.click(5, 5);
    await expect(dialog).toHaveCount(0);
  }
  // Dark mode draws the dialog in other colors than Light.
  expect(backgrounds[1]).not.toBe(backgrounds[0]);
});

test('Table and Tree text can be selected (#1264)', async ({ page, context, browserName }) => {
  if (browserName === 'chromium') {
    await context.grantPermissions(['clipboard-read', 'clipboard-write'], { origin: APP_URL });
  }
  const { view, tree } = await openInspector(page, NOTEBOOK, 'ships');
  const dialog = await openViewer(page, view, tree, 'ships');
  await expect(range(dialog)).toContainText('of 2,000');
  await expect(tableRows(dialog).first()).toBeVisible();
  const count = await tableRows(dialog).count();
  const crumbs = dialog.getByRole('navigation', { name: 'Variable path' });

  const selection = () => page.evaluate(() => String(window.getSelection()));
  /** Drags from one edge of an element to the other and returns the page's selection. */
  const dragAcross = async (target: Locator) => {
    await page.evaluate(() => window.getSelection()?.removeAllRanges());
    const box = (await target.boundingBox())!;
    const y = box.y + box.height / 2;
    await page.mouse.move(box.x + 2, y);
    await page.mouse.down();
    await page.mouse.move(box.x + box.width - 2, y, { steps: 8 });
    await page.mouse.up();
    return selection();
  };
  /** A drag across a selectable element selects some of its text, and only its text. */
  const expectSelectable = async (target: Locator, what: string) => {
    const text = ((await target.textContent()) ?? '').trim();
    expect(text, `${what} text`).not.toBe('');
    const picked = (await dragAcross(target)).trim();
    expect(picked, `${what} selection`).not.toBe('');
    expect(text, `${what} selection is within it`).toContain(picked);
    return picked;
  };
  /** A drag across a control or header selects nothing. */
  const expectUnselectable = async (target: Locator, what: string) => {
    expect((await dragAcross(target)).trim(), `${what} selection`).toBe('');
  };

  // Table: a drag across the first row's key, type and value cells selects their
  // text and doesn't drill in.
  const first = tableRows(dialog).first();
  await expectSelectable(first.locator('.variable-modal-cell-key'), 'key cell');
  await expectSelectable(first.locator('.variable-modal-cell-type'), 'type cell');
  const valueCell = first.locator('.variable-modal-cell-value');
  const valuePicked = await expectSelectable(valueCell, 'value cell');
  await expect(crumbs).toHaveCount(0);
  await expect(tableRows(dialog)).toHaveCount(count);

  // The badge in the value cell isn't selected by a drag across the whole cell.
  const cellBadge = first.locator('.variable-modal-cell-badge');
  await expect(cellBadge).toBeVisible();
  const cellBadgeText = ((await cellBadge.textContent()) ?? '').trim();
  expect(cellBadgeText).not.toBe('');
  const cellBox = (await valueCell.boundingBox())!;
  const badgeBox = (await cellBadge.boundingBox())!;
  const cellY = cellBox.y + cellBox.height / 2;
  await page.evaluate(() => window.getSelection()?.removeAllRanges());
  await page.mouse.move(cellBox.x + 2, cellY);
  await page.mouse.down();
  await page.mouse.move(badgeBox.x + badgeBox.width - 1, cellY, { steps: 8 });
  await page.mouse.up();
  const throughBadge = await selection();
  expect(throughBadge.trim(), 'drag through the badge selects the value').not.toBe('');
  expect(throughBadge, 'drag through the badge leaves it out').not.toContain(cellBadgeText);

  // A drag across the value text, selected, is what ⌘C copies (Chromium has a clipboard here).
  if (browserName === 'chromium') {
    await dragAcross(valueCell);
    await page.keyboard.press('ControlOrMeta+c');
    const copied = await page.evaluate(() => navigator.clipboard.readText());
    expect(copied).toBe(await selection());
    expect(copied.trim()).toBe(valuePicked);
  }

  // Headers and buttons stay unselectable.
  await expectUnselectable(dialog.locator('.variable-modal-table thead th').first(), 'header');
  await expectUnselectable(first.getByRole('button').first(), 'row button');

  // A double-click on an expandable row (the ships are objects) still drills in.
  await first.locator('.variable-modal-cell-type').dblclick();
  // The breadcrumb appears, its first crumb the parent, and the dialog shows the child.
  await expect(crumbs.getByRole('button').first()).toHaveText('ships');
  await expect(range(dialog)).not.toContainText('of 2,000');
  await crumbs.getByRole('button').first().click();
  await expect(crumbs).toHaveCount(0);

  // Tree: a drag across a row's name and value selects them, not the badge or buttons.
  await dialog.getByRole('button', { name: 'Tree', exact: true }).click();
  const treeView = dialog.getByRole('treegrid', { name: 'ships tree' });
  const treeRow = treeView.locator('.variable-row').first();
  await expect(treeRow).toBeVisible();
  await expectSelectable(treeRow.locator('.variable-name'), 'tree name');
  const treeValue = treeRow.locator('.variable-value');
  await expect(treeValue).toBeVisible();
  await expectSelectable(treeValue, 'tree value');
  const treeBadge = treeRow.locator('.variable-badge');
  await expect(treeBadge).toBeVisible();
  const treeBadgeText = ((await treeBadge.textContent()) ?? '').trim();
  expect(treeBadgeText).not.toBe('');
  const nameBox = (await treeRow.locator('.variable-name').boundingBox())!;
  const treeBadgeBox = (await treeBadge.boundingBox())!;
  const treeY = nameBox.y + nameBox.height / 2;
  await page.evaluate(() => window.getSelection()?.removeAllRanges());
  await page.mouse.move(nameBox.x + 2, treeY);
  await page.mouse.down();
  await page.mouse.move(treeBadgeBox.x + treeBadgeBox.width - 1, treeY, { steps: 8 });
  await page.mouse.up();
  const treeThrough = await selection();
  expect(treeThrough.trim(), 'tree drag through the badge selects the row text').not.toBe('');
  expect(treeThrough, 'tree drag through the badge leaves it out').not.toContain(treeBadgeText);
  await expectUnselectable(treeRow.getByRole('button').first(), 'tree toggle');
});

// Touch screens (#1202, from #273): the viewer's view tabs, pager controls and
// the breadcrumb's ⤢ are 44px targets, and Table, Tree, Raw, paging and Close
// all work by tap, at iPad and iPhone widths.
for (const [device, viewport] of [
  ['iPad', { width: 820, height: 1180 }],
  ['iPhone', { width: 390, height: 844 }],
] as const) {
  test.describe(`by touch on ${device}`, () => {
    test.use({ hasTouch: true, isMobile: true });

    test('the viewer has 44px targets and works by tap', async ({ page }) => {
      // The notebook opens from the sidebar at iPad width. A phone then hides
      // the sidebar (it would float over the notebook) and narrows the window.
      await page.setViewportSize({ width: 820, height: 1180 });
      const { view, tree } = await openInspector(page, NOTEBOOK, 'ships');
      if (viewport.width < 720) {
        await page.getByRole('button', { name: 'Hide Sidebar' }).tap();
        await expect(page.getByRole('button', { name: 'Show Sidebar' })).toBeVisible();
      }
      await page.setViewportSize(viewport);
      await expect(row(tree, 'ships')).toBeVisible();
      // Apple's 44pt touch target, in both directions.
      const atLeast44 = async (target: Locator) => {
        const box = (await target.boundingBox())!;
        const name =
          (await target.getAttribute('aria-label')) ?? (await target.textContent())?.trim();
        expect(box.height, `${name} height`).toBeGreaterThanOrEqual(44);
        expect(box.width, `${name} width`).toBeGreaterThanOrEqual(44);
      };

      // Focus ships, then open it from the breadcrumb's ⤢.
      await row(tree, 'ships').first().tap();
      await view.getByRole('button', { name: 'Focus ships' }).first().tap();
      const crumbs = view.getByRole('navigation', { name: 'Focused variable path' });
      const expand = crumbs.getByRole('button', { name: 'Open ships in modal' });
      await expect(expand).toBeVisible();
      await atLeast44(expand);
      await expand.tap();
      const dialog = page.getByRole('dialog', { name: 'ships' });
      await expect(dialog).toBeVisible();
      await expect(tableRows(dialog)).toHaveCount(100, { timeout: 30_000 });

      // View tabs: 44px tall, and each tap switches the view.
      for (const name of ['Table', 'Tree', 'Raw']) {
        await atLeast44(dialog.getByRole('button', { name, exact: true }));
      }
      await dialog.getByRole('button', { name: 'Tree', exact: true }).tap();
      await expect(dialog.getByRole('treegrid', { name: 'ships tree' })).toBeVisible();
      await dialog.getByRole('button', { name: 'Raw', exact: true }).tap();
      await expect(dialog.locator('.variable-modal-raw-pre')).toContainText('s0000');
      await dialog.getByRole('button', { name: 'Table', exact: true }).tap();
      await expect(dialog.getByRole('button', { name: 'Table', exact: true })).toHaveAttribute(
        'aria-pressed',
        'true',
      );
      await expect(tableRows(dialog).first()).toContainText('s0000');
      // The touch buttons' wider padding is in the column width too.
      await expectActionsColumnSlack(tableRows(dialog).first());

      // Pager: 44px buttons and page size, and Next / Last / First by tap.
      const pager = footer(dialog);
      await pagerSettled(pager);
      for (const label of ['First', 'Previous', 'Next', 'Last']) {
        await atLeast44(pager.getByRole('button', { name: `${label} page of ships` }));
      }
      const size = pager.getByRole('combobox', { name: 'Modal page size' });
      await atLeast44(size);
      // WebKit sizes a native select itself, so on touch it is drawn plain (#1275):
      // its own chevron still shows that it opens a menu.
      expect(await size.evaluate(el => getComputedStyle(el).backgroundImage)).toContain('gradient');
      await pager.getByRole('button', { name: 'Next page of ships' }).tap();
      await expect(range(dialog)).toContainText('101–200 of 2,000');
      await pagerSettled(pager);
      await pager.getByRole('button', { name: 'Last page of ships' }).tap();
      await expect(range(dialog)).toContainText('1,901–2,000 of 2,000');
      await pagerSettled(pager);
      await pager.getByRole('button', { name: 'First page of ships' }).tap();
      await expect(range(dialog)).toContainText('1–100 of 2,000');

      // Close dismisses it.
      const close = dialog.getByRole('button', { name: 'Close' });
      await atLeast44(close);
      await close.tap();
      await expect(dialog).toHaveCount(0);
    });
  });
}
