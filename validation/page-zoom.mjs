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
      source: '# Zoom\n\n[![linked](attachment:a.png)](https://example.com)\n\n![](attachment:a.png)' },
    { cell_type: 'code', id: 'c', metadata: {}, execution_count: 1, source: 'x', outputs: [
      output({ 'image/svg+xml': svg(640, 480) }),
      output({ 'image/svg+xml': svg(1600, 400), 'text/plain': 'A wide chart' }),
      output({ 'image/png': png, 'text/plain': 'One pixel' }),
      output({ 'image/svg+xml': svg(800, 1200), 'text/plain': 'A tall chart with a long description. '.repeat(5).trim() }),
    ] },
    // Enough text that the page scrolls.
    { cell_type: 'markdown', id: 'f', metadata: {}, source: 'Filler paragraph.\n\n'.repeat(80) },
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
    focus: document.activeElement === box, caption: getComputedStyle(cap).display === 'none' ? null : cap.textContent,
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
  check(await page.locator('article img.zoomable').count() === 5, 'desktop: five zoomable images, the linked one left out');
  const m = await open(page, 0);
  check(m.open && m.caption === null, 'desktop: a Markdown image opens, with no caption for empty alt text');
  await shut(page);
  const a = await open(page, 1);
  check(a.open && a.zoomed && a.focus, 'desktop: click opens, page locked, focus on the dialog');
  check(a.caption === null, 'desktop: no caption for the stand-in alt text');
  check(a.width > 640 + 24 && !a.clipX && !a.clipY, `desktop: SVG scales up and fits without a caption (${a.width}x${a.height})`);
  const y = await page.evaluate(() => scrollY);
  await page.mouse.move(700, 450);
  await page.mouse.wheel(0, 600);
  await page.waitForTimeout(200);
  check(await page.evaluate(() => scrollY) === y, 'desktop: the page does not scroll behind the overlay');
  await page.screenshot({ path: path.join(out, 'desktop.png') });
  await page.emulateMedia({ media: 'print' });
  check(await page.evaluate(() => getComputedStyle(document.documentElement).overflow === 'visible'
    && getComputedStyle(document.querySelector('.lightbox')).display === 'none'),
    'desktop: printing while zoomed hides the overlay and drops the scroll lock');
  await page.emulateMedia({ media: 'screen' });
  const s = await shut(page);
  check(!s.open && !s.zoomed && s.focus, 'desktop: Escape closes and returns focus');
  const b = await open(page, 2);
  check(b.caption === 'A wide chart' && !b.clipX && !b.clipY, 'desktop: captioned wide SVG fits');
  await shut(page);
  const c = await open(page, 3);
  check(Math.round(c.width) === 25, `desktop: bitmap stays at its own size (${c.width})`);
  await page.mouse.click(5, 5);
  check(await page.locator('.lightbox').isHidden(), 'desktop: a click closes');
  // An image not loaded yet is fitted again when it loads.
  const fresh = await page.evaluate(async () => {
    const img = document.querySelectorAll('article img.zoomable')[1];
    img.src = 'data:image/svg+xml,' + encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" width="300" height="600" viewBox="0 0 300 600"><rect width="300" height="600"/></svg>');
    const before = img.complete;
    img.click();
    const big = document.querySelector('.lightbox img');
    await new Promise(r => (img.complete && img.naturalWidth ? r() : img.addEventListener('load', r, { once: true })));
    await new Promise(r => setTimeout(r, 50));
    const r = big.getBoundingClientRect();
    return { before, ratio: (r.height - 24) / (r.width - 24) };
  });
  check(fresh.before === false && Math.abs(fresh.ratio - 2) < 0.02,
    `desktop: an image not loaded yet gets its own size on load (${JSON.stringify(fresh)})`);
  await shut(page);
  // An image with no size at all keeps none of the last one's.
  const broken = await page.evaluate(async () => {
    const img = document.querySelectorAll('article img.zoomable')[1];
    await new Promise(r => { img.addEventListener('error', r, { once: true }); img.src = 'data:image/png;base64,AAAA'; });
    img.click();
    return document.querySelector('.lightbox img').style.width;
  });
  check(broken === '', `desktop: a broken image keeps no earlier size (${broken})`);
  await shut(page);
  await page.focus('article img.zoomable');
  await page.keyboard.press('Space');
  check(await page.locator('.lightbox').isVisible(), 'desktop: Space opens and stays open');
  await page.keyboard.press('Tab');
  await page.keyboard.press('Tab');
  check(await page.evaluate(() => document.activeElement.className) === 'lightbox-close', 'desktop: Tab stays on Close');
  await page.keyboard.press('Enter');
  check(await page.locator('.lightbox').isHidden(), 'desktop: Enter on Close closes');
  check(errors.length === 0, `desktop: no errors or requests: ${errors.join('; ')}`);
  await page.close();
}
{
  const { page, errors } = await load({ width: 700, height: 800 });
  const a = await open(page, 1);
  check(!a.clipX && !a.clipY, `700px: chart fits the width (${a.width}x${a.height})`);
  check(errors.length === 0, `700px: no errors or requests: ${errors.join('; ')}`);
  await page.close();
}
{
  const { page, errors } = await load({ width: 375, height: 740 });
  const w = await open(page, 2);
  check(w.width >= 1600 && w.clipX && !w.clipY, `phone: wide SVG at its own size, scrolling sideways (${w.width})`);
  await shut(page);
  const a = await open(page, 1);
  check(a.width >= 640 && !a.clipY, `phone: chart at its own size, no vertical scroll (${a.width}x${a.height})`);
  await shut(page);
  await open(page, 4);
  const t = await page.evaluate(() => ({
    frame: document.querySelector('.lightbox-frame').getBoundingClientRect(),
    close: document.querySelector('.lightbox-close').getBoundingClientRect(),
    cap: document.querySelector('.lightbox-cap').getBoundingClientRect(),
  }));
  // Inside the overlay's padding: 3.5rem above (clear of Close), 1.25rem below.
  check(t.frame.top >= 55.5 && t.frame.top >= t.close.bottom && t.cap.bottom <= 720.5,
    `phone: a long caption leaves the frame clear of Close (${JSON.stringify(t)})`);
  check(errors.length === 0, `phone: no errors or requests: ${errors.join('; ')}`);
  await page.close();
}
await browser.close();
if (failures.length) {
  console.error(`page-zoom: ${failures.length} failed:\n  ${failures.join('\n  ')}`);
  process.exit(1);
}
console.log('page-zoom: ok');
