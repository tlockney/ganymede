// UI theming (#856): switching themes and forcing Light/Dark in Settings,
// verifying computed CSS tokens, SVG recoloring, and reload persistence.
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { expect, test } from '@playwright/test';
import { ROOT_DIR } from './env';
import { openNotebook, openWithToken, removeFromServer } from './helpers';

const SVG_NOTEBOOK = 'theme-svg-check.ipynb';

function writeSvgNotebook() {
  const nb = {
    nbformat: 4,
    nbformat_minor: 5,
    metadata: {
      kernelspec: { name: 'typescript', display_name: 'TypeScript', language: 'typescript' },
    },
    cells: [
      {
        id: 'svg-cell',
        cell_type: 'code',
        execution_count: 1,
        metadata: {},
        source: ['// saved svg output'],
        outputs: [
          {
            output_type: 'display_data',
            metadata: {},
            data: {
              'image/svg+xml':
                '<svg xmlns="http://www.w3.org/2000/svg" width="120" height="32" fill="currentColor"><text x="4" y="20">Axes</text></svg>',
            },
          },
        ],
      },
    ],
  };
  writeFileSync(join(ROOT_DIR, SVG_NOTEBOOK), JSON.stringify(nb));
}

test.afterEach(async () => {
  await removeFromServer(SVG_NOTEBOOK);
});

test('switches themes and forced appearance, recolors SVGs, and persists across reload', async ({
  page,
}) => {
  writeSvgNotebook();
  await page.emulateMedia({ colorScheme: 'light' });
  await openWithToken(page);
  await openNotebook(page, SVG_NOTEBOOK);

  const svgImg = page.locator('[data-mime-type="image/svg+xml"] img').first();
  await expect(svgImg).toBeVisible();

  const rootVars = () =>
    page.evaluate(() => {
      const style = getComputedStyle(document.documentElement);
      return {
        theme: document.documentElement.dataset.theme,
        scheme: document.documentElement.dataset.scheme,
        windowBg: style.getPropertyValue('--window-bg').trim(),
        text: style.getPropertyValue('--text').trim(),
        jpLight: document.body.dataset.jpThemeLight,
      };
    });

  // Starts on default Ganymede light.
  await expect.poll(rootVars).toEqual({
    theme: 'ganymede',
    scheme: 'light',
    windowBg: '#fbf9f5',
    text: '#1d1d1f',
    jpLight: 'true',
  });
  const initialSvgSrc = await svgImg.getAttribute('src');
  expect(decodeURIComponent(initialSvgSrc ?? '')).toContain('color="#1d1d1f"');

  // Open Settings, pick Solarized + Dark, verify live preview + SVG recolor, then Save.
  await page.getByRole('button', { name: 'Settings' }).click();
  const dialog = page.getByRole('dialog', { name: 'Settings' });
  await expect(dialog).toBeVisible();

  await dialog.getByRole('radio', { name: /Solarized/ }).click();
  await dialog.getByRole('radio', { name: 'Dark' }).click();

  await expect.poll(rootVars).toEqual({
    theme: 'solarized',
    scheme: 'dark',
    windowBg: '#002b36',
    text: '#eee8d5',
    jpLight: 'false',
  });
  await expect
    .poll(async () => decodeURIComponent((await svgImg.getAttribute('src')) ?? ''))
    .toContain('color="#eee8d5"');

  // Switching to another dark theme (Nord dark) recolors the SVG again without changing scheme.
  await dialog.getByRole('radio', { name: /Nord/ }).click();
  await expect.poll(rootVars).toEqual({
    theme: 'nord',
    scheme: 'dark',
    windowBg: '#242933',
    text: '#eceff4',
    jpLight: 'false',
  });
  await expect
    .poll(async () => decodeURIComponent((await svgImg.getAttribute('src')) ?? ''))
    .toContain('color="#eceff4"');

  await dialog.getByRole('button', { name: 'Save', exact: true }).click();
  await expect(dialog).toHaveCount(0);

  // Persists across reload despite OS staying light.
  await page.reload();
  await openWithToken(page);
  await openNotebook(page, SVG_NOTEBOOK);
  await expect.poll(rootVars).toEqual({
    theme: 'nord',
    scheme: 'dark',
    windowBg: '#242933',
    text: '#eceff4',
    jpLight: 'false',
  });
  const reloadedSvg = page.locator('[data-mime-type="image/svg+xml"] img').first();
  await expect(reloadedSvg).toBeVisible();
  const reloadedSvgSrc = await reloadedSvg.getAttribute('src');
  expect(decodeURIComponent(reloadedSvgSrc ?? '')).toContain('color="#eceff4"');

  // Cancel rolls back an unsaved preview.
  await page.getByRole('button', { name: 'Settings' }).click();
  await dialog.getByRole('radio', { name: /Tahoe/ }).click();
  await dialog.getByRole('radio', { name: 'Light' }).click();
  await expect.poll(async () => (await rootVars()).theme).toBe('tahoe');
  await dialog.getByRole('button', { name: 'Cancel', exact: true }).click();
  await expect(dialog).toHaveCount(0);
  await expect.poll(rootVars).toEqual({
    theme: 'nord',
    scheme: 'dark',
    windowBg: '#242933',
    text: '#eceff4',
    jpLight: 'false',
  });
});
