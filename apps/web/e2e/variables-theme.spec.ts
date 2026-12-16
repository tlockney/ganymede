// The Variables inspector's compact rows and its colors across the themes
// (#1202, checks moved from #399): each variable is one line with a count
// badge, and its text, the ƒ toggle, the Sort menu, the Pin and Run buttons
// and the error stripe have WCAG AA contrast on Ganymede, Tahoe, Solarized
// and Nord, in Light and Dark. The same helper checks the expanded viewer.
import { expect, type Locator, type Page, test } from '@playwright/test';
import { openInspector, row, runInLastCell, useDataNotebook } from './inspector-helpers';

useDataNotebook('Inspector.ipynb');

type Mode = 'Light' | 'Dark';
const THEMES = ['Ganymede', 'Tahoe', 'Solarized', 'Nord'] as const;
const MODES: Mode[] = ['Light', 'Dark'];

/** What the page shows for an element: its text color, and the color behind it blended down the ancestors. */
async function colors(target: Locator, property: 'color' | 'borderLeftColor' = 'color') {
  return target.first().evaluate((el, prop) => {
    const canvas = document.createElement('canvas');
    canvas.width = canvas.height = 1;
    const ctx = canvas.getContext('2d', { willReadFrequently: true })!;
    // Any CSS color (color-mix, oklab) as sRGB + alpha, by painting one pixel.
    const rgba = (css: string): [number, number, number, number] => {
      ctx.clearRect(0, 0, 1, 1);
      ctx.fillStyle = '#000';
      ctx.fillStyle = css;
      ctx.fillRect(0, 0, 1, 1);
      const [r, g, b, a] = ctx.getImageData(0, 0, 1, 1).data;
      return [r, g, b, a / 255];
    };
    const fg = rgba(getComputedStyle(el)[prop]);
    // Layers from the element up to the page; blend them over the root's.
    const layers: [number, number, number, number][] = [];
    for (let n: Element | null = el; n; n = n.parentElement) {
      const bg = getComputedStyle(n).backgroundColor;
      const c = rgba(bg);
      if (c[3] > 0) layers.push(c);
      if (c[3] === 1) break;
    }
    let base: [number, number, number] = [255, 255, 255];
    for (const [r, g, b, a] of layers.reverse()) {
      base = [r * a + base[0] * (1 - a), g * a + base[1] * (1 - a), b * a + base[2] * (1 - a)];
    }
    const text: [number, number, number] = [
      fg[0] * fg[3] + base[0] * (1 - fg[3]),
      fg[1] * fg[3] + base[1] * (1 - fg[3]),
      fg[2] * fg[3] + base[2] * (1 - fg[3]),
    ];
    return { text, background: base };
  }, property);
}

const luminance = ([r, g, b]: number[]) => {
  const lin = (v: number) => {
    const c = v / 255;
    return c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4;
  };
  return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b);
};
const ratio = (a: number[], b: number[]) => {
  const [hi, lo] = [luminance(a), luminance(b)].sort((x, y) => y - x);
  return (hi + 0.05) / (lo + 0.05);
};

/** The text of `target` against what is behind it must reach `min` (4.5 for text). */
async function expectContrast(
  target: Locator,
  label: string,
  min = 4.5,
  property: 'color' | 'borderLeftColor' = 'color',
) {
  await expect(target.first(), label).toBeVisible();
  const { text, background } = await colors(target, property);
  expect(
    ratio(text, background),
    `${label}: ${text.map(Math.round)} on ${background.map(Math.round)}`,
  ).toBeGreaterThanOrEqual(min);
}

async function useTheme(page: Page, theme: string, mode: Mode) {
  await page.getByRole('button', { name: 'Settings' }).click();
  const dialog = page.getByRole('dialog', { name: 'Settings' });
  await dialog.getByRole('radio', { name: new RegExp(theme) }).click();
  await dialog.getByRole('radio', { name: mode, exact: true }).click();
  await dialog.getByRole('button', { name: 'Save', exact: true }).click();
  await expect(dialog).toHaveCount(0);
  await expect(page.locator('html')).toHaveAttribute('data-theme', theme.toLowerCase());
  await expect(page.locator('html')).toHaveAttribute('data-scheme', mode.toLowerCase());
}

test('shows each variable on one compact line with its count badge, and Map entries with →', async ({
  page,
}) => {
  const { view, tree } = await openInspector(page, 'Inspector.ipynb', 'moons');
  await runInLastCell(
    page,
    'const label = "Io"; const count = 4; const ok = true; const info = { a: 1, b: 2, c: 3 };',
  );
  await expect(row(tree, 'info')).toBeVisible({ timeout: 30_000 });
  await view.locator('.inspector-fn-toggle').click();
  for (const name of ['label', 'count', 'ok', 'orbitalPeriod', 'info', 'moons', 'flights']) {
    await expect(row(tree, name), name).toBeVisible();
  }

  // One line each: a row is no taller than a line of text with its padding.
  const heights = await tree
    .locator('[role="row"][aria-level="1"]')
    .evaluateAll(rows => rows.map(r => Math.round(r.getBoundingClientRect().height)));
  expect(heights.length).toBeGreaterThanOrEqual(7);
  for (const h of heights) expect(h).toBeLessThanOrEqual(32);
  expect(Math.max(...heights) - Math.min(...heights)).toBeLessThanOrEqual(2);

  // Count badges: [N] for an array, Map(5,000) for the Map, {N} for an object.
  await expect(row(tree, 'moons').locator('.variable-badge')).toHaveText('[4]');
  await expect(row(tree, 'flights').locator('.variable-badge')).toHaveText('Map(5,000)');
  await expect(row(tree, 'info').locator('.variable-badge')).toHaveText('{3}');

  // A Map entry reads key → value.
  await tree.getByRole('button', { name: 'Expand flights' }).click();
  await expect(tree.getByText('→').first()).toBeVisible();
});

test('the inspector keeps WCAG AA contrast across the four themes in Light and Dark', async ({
  page,
}) => {
  test.setTimeout(240_000);
  const { view, tree } = await openInspector(page, 'Inspector.ipynb', 'moons');
  await runInLastCell(page, 'const info = { a: 1 };');
  await expect(row(tree, 'info')).toBeVisible({ timeout: 30_000 });
  await view.locator('.inspector-fn-toggle').click();

  const input = view.getByRole('textbox', { name: 'Read-only expression' });
  for (const theme of THEMES) {
    for (const mode of MODES) {
      const here = `${theme} ${mode}`;
      await useTheme(page, theme, mode);
      await expectContrast(row(tree, 'moons').locator('.variable-name'), `${here}: variable name`);
      await expectContrast(row(tree, 'moons').locator('.variable-badge'), `${here}: badge`);
      await expectContrast(
        row(tree, 'orbitalPeriod').locator('.variable-name'),
        `${here}: function name`,
      );
      await expectContrast(row(tree, 'moons').locator('.variable-value'), `${here}: value`);
      await expectContrast(view.locator('.inspector-fn-toggle'), `${here}: ƒ toggle`);
      await expectContrast(view.locator('.inspector-sort-select'), `${here}: Sort menu`);

      // A result offers Pin; Run is the form's button.
      await input.fill('moons.length');
      await input.press('Enter');
      await expectContrast(view.getByRole('button', { name: /^Pin / }), `${here}: Pin`);
      await input.fill('moons.length');
      await expectContrast(view.locator('.inspector-eval-run'), `${here}: Run`);

      // An error has its message and its stripe.
      await input.fill('nope + 1');
      await input.press('Enter');
      const error = view.locator('.inspector-eval-error');
      await expectContrast(error.locator('.inspector-eval-error-msg'), `${here}: error text`);
      await expectContrast(error, `${here}: error stripe`, 3, 'borderLeftColor');
    }
  }
});

test('the expanded viewer keeps WCAG AA contrast across the four themes in Light and Dark', async ({
  page,
}) => {
  test.setTimeout(240_000);
  const { view, tree } = await openInspector(page, 'Inspector.ipynb', 'moons');
  await row(tree, 'moons').hover();
  await view.getByRole('button', { name: 'Open moons in modal' }).click({ force: true });
  const dialog = page.getByRole('dialog', { name: 'moons' });
  await expect(dialog).toBeVisible();
  for (const theme of THEMES) {
    for (const mode of MODES) {
      const here = `${theme} ${mode}`;
      // Settings sits behind the viewer's backdrop: close it, change, open again.
      await page.keyboard.press('Escape');
      await expect(dialog).toHaveCount(0);
      await useTheme(page, theme, mode);
      await row(tree, 'moons').hover();
      await view.getByRole('button', { name: 'Open moons in modal' }).click({ force: true });
      await expect(dialog).toBeVisible();
      await expectContrast(dialog.getByRole('heading').first(), `${here}: title`);
      await expectContrast(
        dialog.locator('.variable-modal-view-btn.is-active'),
        `${here}: active view`,
      );
      await expectContrast(
        dialog.locator('.variable-modal-view-btn:not(.is-active)').first(),
        `${here}: other view`,
      );
      await expectContrast(dialog.locator('.variable-modal-type'), `${here}: type`);
      await expectContrast(
        dialog.locator('.variable-modal-heading .variable-badge'),
        `${here}: badge`,
      );
      await expectContrast(dialog.getByRole('button', { name: /^Copy/ }).first(), `${here}: Copy`);
    }
  }
});
