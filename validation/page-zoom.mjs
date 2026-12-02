// Image zoom in a published notebook page (#1075), in headless Chromium:
// publishes a fixture notebook with `ganymede nb publish` and checks the
// overlay the page's script builds. The page is opened from file://, so
// nothing is served.
//
// Usage: node page-zoom.mjs <ganymede> <out-dir>
// Env: CHROMIUM (optional browser binary)
import { chromium } from 'playwright';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';

const [ganymede, out] = process.argv.slice(2);
fs.mkdirSync(out, { recursive: true });

const svg = (w, h) =>
  `<svg xmlns="http://www.w3.org/2000/svg" width="${w}" height="${h}" viewBox="0 0 ${w} ${h}"><rect width="${w}" height="${h}" fill="#2e6e64"/></svg>`;
// A 1x1 PNG.
const png = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==';
const output = data => ({ output_type: 'display_data', metadata: {}, data });
const notebook = {
  nbformat: 4, nbformat_minor: 5,
  metadata: { kernelspec: { name: 'x', display_name: 'X' } },
  cells: [
    { cell_type: 'markdown', id: 'm', metadata: {}, attachments: { 'a.png': { 'image/png': png } },
      source: '# Zoom\n\n[![linked](attachment:a.png)](https://example.com)' },
    { cell_type: 'code', id: 'c', metadata: {}, execution_count: 1, source: 'x', outputs: [
      output({ 'image/svg+xml': svg(640, 480) }),
      output({ 'image/svg+xml': svg(1600, 400), 'text/plain': 'A wide chart' }),
      output({ 'image/png': png, 'text/plain': 'One pixel' }),
    ] },
  ],
};
const nbPath = path.join(out, 'zoom.ipynb');
const html = path.join(out, 'zoom.html');
fs.writeFileSync(nbPath, JSON.stringify(notebook));
execFileSync(ganymede, ['nb', 'publish', nbPath, '-o', html], { stdio: 'inherit' });

const failures = [];
const check = (ok, what) => { if (!ok) failures.push(what); };
// CHROMIUM: a browser binary other than Playwright's own, for a local run.
const browser = await chromium.launch({ executablePath: process.env.CHROMIUM || undefined });

async function load(viewport) {
  const page = await browser.newPage({ viewport });
  const errors = [];
  page.on('pageerror', e => errors.push(e.message));
  page.on('request', r => { if (!/^(file|data):/.test(r.url())) errors.push(`request ${r.url()}`); });
  await page.goto(`file://${path.resolve(html)}`);
  await page.evaluate(() => Promise.all([...document.images].map(i => { i.loading = 'eager'; return i.decode().catch(() => {}); })));
  return { page, errors };
}
// Opens the zoomable image `n` with a click and reports the overlay.
const open = (page, n) => page.evaluate(n => {
  const img = document.querySelectorAll('article img.zoomable')[n];
  img.click();
  const box = document.querySelector('.lightbox'), frame = box.querySelector('.lightbox-frame');
  const big = box.querySelector('img'), cap = box.querySelector('.lightbox-cap');
  return {
    open: !box.hidden, zoomed: document.documentElement.classList.contains('zoomed'),
    focus: document.activeElement === box, caption: cap.hidden ? null : cap.textContent,
    width: big.getBoundingClientRect().width, height: big.getBoundingClientRect().height,
    clipX: frame.scrollWidth > frame.clientWidth, clipY: frame.scrollHeight > frame.clientHeight,
  };
}, n);
const shut = async page => {
  await page.keyboard.press('Escape');
  return page.evaluate(() => ({
    open: !document.querySelector('.lightbox').hidden,
    zoomed: document.documentElement.classList.contains('zoomed'),
    focus: document.activeElement?.classList.contains('zoomable'),
  }));
};

{
  const { page, errors } = await load({ width: 1440, height: 900 });
  check(await page.locator('article img.zoomable').count() === 3, 'desktop: three zoomable images, the linked one left out');
  const a = await open(page, 0);
  check(a.open && a.zoomed && a.focus, 'desktop: click opens, page locked, focus on the dialog');
  check(a.caption === null, 'desktop: no caption for the stand-in alt text');
  check(a.width > 640 + 24 && !a.clipX && !a.clipY, `desktop: SVG scales up and fits without a caption (${a.width}x${a.height})`);
  const s = await shut(page);
  check(!s.open && !s.zoomed && s.focus, 'desktop: Escape closes and returns focus');
  const b = await open(page, 1);
  check(b.caption === 'A wide chart' && !b.clipX && !b.clipY, 'desktop: captioned wide SVG fits');
  await shut(page);
  const c = await open(page, 2);
  check(Math.round(c.width) === 25, `desktop: bitmap stays at its own size (${c.width})`);
  await page.mouse.click(5, 5);
  check(await page.locator('.lightbox').isHidden(), 'desktop: a click closes');
  await page.focus('article img.zoomable');
  await page.keyboard.press('Space');
  check(await page.locator('.lightbox').isVisible(), 'desktop: Space opens and stays open');
  await page.keyboard.press('Tab');
  await page.keyboard.press('Tab');
  check(await page.evaluate(() => document.activeElement.className) === 'lightbox-close', 'desktop: Tab stays on Close');
  await page.keyboard.press('Enter');
  check(await page.locator('.lightbox').isHidden(), 'desktop: Enter on Close closes');
  await page.screenshot({ path: path.join(out, 'desktop.png') });
  check(errors.length === 0, `desktop: no errors or requests: ${errors.join('; ')}`);
  await page.close();
}
{
  const { page, errors } = await load({ width: 375, height: 740 });
  const w = await open(page, 1);
  check(w.width >= 1600 && w.clipX && !w.clipY, `phone: wide SVG at its own size, scrolling sideways (${w.width})`);
  await shut(page);
  const a = await open(page, 0);
  check(a.width >= 640 && !a.clipY, `phone: chart at its own size, no vertical scroll (${a.width}x${a.height})`);
  check(errors.length === 0, `phone: no errors or requests: ${errors.join('; ')}`);
  await page.close();
}
await browser.close();
if (failures.length) {
  console.error(`page-zoom: ${failures.length} failed:\n  ${failures.join('\n  ')}`);
  process.exit(1);
}
console.log('page-zoom: ok');
