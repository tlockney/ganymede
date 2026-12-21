import '../test/notebook-env';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { EditorLanguageRegistry } from '@jupyterlab/codemirror';
import bundledPages from 'virtual:reference-docs';
import { buildReferenceIndex } from '../../scripts/reference-docs';
import { catalogTheme, THEME_STORAGE_KEY as APP_THEME_STORAGE_KEY } from './app-theme';
import {
  classifyReferenceHref,
  COPY_RESET_MS,
  exampleActions,
  extractMarkdownHeadings,
  frameExamplePost,
  installReferenceTheme,
  isSafeReferenceImageSrc,
  mountReferenceApp,
  parseReferenceLocation,
  renderReferenceFragment,
  renderReferenceMarkdown,
  resolveReferenceTheme,
  slugify,
  type ReferencePage,
} from './reference';

const DEVICE_REFERENCE_MD = readFileSync(
  join(process.cwd(), 'packages/device/docs/reference.md'),
  'utf8',
);

const cleanups: Array<() => void> = [];

afterEach(() => {
  while (cleanups.length > 0) cleanups.pop()!();
  window.__ganymedeReference?.setInsertEnabled(false);
  delete window.__ganymedeReference;
  delete (navigator as unknown as { clipboard?: Clipboard }).clipboard;
  document.body.innerHTML = '';
  delete document.documentElement.dataset.theme;
  document.documentElement.style.colorScheme = '';
  delete document.body.dataset.jpThemeLight;
  delete document.body.dataset.jpThemeName;
  localStorage.clear();
  window.history.replaceState(null, '', '/reference.html');
});

describe('slugify', () => {
  it('matches VitePress heading anchors used by device and cdp-kernel docs', () => {
    expect(slugify('`device.info(options?)`')).toBe('device-info-options');
    expect(slugify('`device.sound.player(data, options?)`')).toBe(
      'device-sound-player-data-options',
    );
    expect(slugify('`` jupyter.md`…` ``')).toBe('jupyter-md');
    expect(slugify('`jupyter.$display`')).toBe('jupyter-display');
    expect(slugify('`widget.get(key)`')).toBe('widget-get-key');
    expect(slugify('2D Canvas')).toBe('_2d-canvas');
  });
});

describe('reference index (#1160)', () => {
  it('lists exactly the level 2 and 3 headings each bundled page renders, by anchor and title', async () => {
    expect(bundledPages.length).toBeGreaterThan(0);
    const index = buildReferenceIndex(bundledPages);
    for (const page of bundledPages) {
      const host = document.createElement('div');
      document.body.append(host);
      const { headings } = await renderReferenceMarkdown(host, page.markdown);
      const rendered = headings.filter(h => h.level === 2 || h.level === 3);
      const entries = index.pages.find(p => p.id === page.id)?.entries ?? [];
      expect(
        entries.map(e => e.anchor),
        page.id,
      ).toEqual(rendered.map(h => h.id));
      expect(
        entries.map(e => e.title),
        page.id,
      ).toEqual(rendered.map(h => h.text));
      host.remove();
    }
  });
});

describe('renderReferenceMarkdown', () => {
  it('renders the real packages/device/docs/reference.md with matching anchors, tables, code, callouts and safe external links', async () => {
    const host = document.createElement('div');
    document.body.append(host);

    const { headings } = await renderReferenceMarkdown(host, DEVICE_REFERENCE_MD);

    // Extracted Markdown headings match the rendered DOM heading IDs 1:1.
    const extracted = extractMarkdownHeadings(DEVICE_REFERENCE_MD);
    expect(extracted.map(h => h.id)).toEqual(headings.map(h => h.id));

    // The build-time index (#1160) lists those same level 2 and 3 anchors.
    const index = buildReferenceIndex([
      {
        id: 'device',
        label: 'device',
        title: 'device reference',
        packageName: '@tlockney/ganymede-device',
        packageVersion: '0.0.0',
        markdown: DEVICE_REFERENCE_MD,
      },
    ]);
    expect(index.pages[0].entries.map(e => e.anchor)).toEqual(
      headings.filter(h => h.level === 2 || h.level === 3).map(h => h.id),
    );
    expect(index.pages[0].entries.map(e => e.title)).toEqual(
      headings.filter(h => h.level === 2 || h.level === 3).map(h => h.text),
    );

    // Every internal `#anchor` link in the real reference doc points to a real rendered heading ID.
    const renderedIds = new Set(
      Array.from(host.querySelectorAll<HTMLElement>('h1, h2, h3, h4, h5, h6')).map(h => h.id),
    );
    expect(renderedIds.has('device-info-options')).toBe(true);
    expect(renderedIds.has('calloptions')).toBe(true);
    expect(renderedIds.has('errors')).toBe(true);

    const internalLinks = Array.from(host.querySelectorAll<HTMLAnchorElement>('a[href^="#"]'));
    expect(internalLinks.length).toBeGreaterThan(80);
    const broken = internalLinks
      .map(a => a.getAttribute('href')!.slice(1))
      .filter(id => !renderedIds.has(id));
    expect(broken).toEqual([]);

    // Tables render inside scroll wrappers.
    const tables = host.querySelectorAll('.ref-table-wrap > table');
    expect(tables.length).toBeGreaterThan(20);

    // Code blocks across the whole document (more than 128 blocks) receive CodeMirror syntax highlighting.
    const tsBlocks = Array.from(host.querySelectorAll('pre > code.language-ts'));
    expect(tsBlocks.length).toBeGreaterThan(150);
    expect(tsBlocks[0]!.querySelectorAll('span').length).toBeGreaterThan(0);
    expect(tsBlocks.at(-1)!.querySelectorAll('span').length).toBeGreaterThan(0);

    // GitHub-style `[!IMPORTANT]` callout is transformed cleanly.
    const callout = host.querySelector('blockquote.ref-callout.ref-callout-important');
    expect(callout).not.toBeNull();
    expect(callout!.querySelector('.ref-callout-title')?.textContent).toBe('Important');
    expect(callout!.textContent).not.toContain('[!IMPORTANT]');

    // External links open safely in a new tab.
    const externalLinks = Array.from(
      host.querySelectorAll<HTMLAnchorElement>('a[href^="https://"]'),
    );
    expect(externalLinks.length).toBeGreaterThan(0);
    for (const a of externalLinks) {
      expect(a.target).toBe('_blank');
      expect(a.rel).toBe('noopener noreferrer');
    }
  }, 15_000);

  it('strips YAML frontmatter, notebook markers and cell fence modifiers before rendering', async () => {
    const host = document.createElement('div');
    document.body.append(host);

    const md = [
      '---',
      'outline: [2, 4]',
      '---',
      '',
      '# Widgets and comms reference',
      '',
      '<!-- notebook: public/notebooks/widgets-reference.ipynb -->',
      '',
      '```ts cell',
      'const w = jupyter.widget({ esm: "export default {}", state: { count: 0 } });',
      '```',
    ].join('\n');

    const { headings } = await renderReferenceMarkdown(host, md);
    expect(headings).toEqual([
      { id: 'widgets-and-comms-reference', level: 1, text: 'Widgets and comms reference' },
    ]);
    expect(host.textContent).not.toContain('outline: [2, 4]');
    const code = host.querySelector('pre > code.language-ts');
    expect(code).not.toBeNull();
    expect(code!.querySelectorAll('span').length).toBeGreaterThan(0);
  });

  it('strips dangerous HTML, media/form elements, scripts, event handlers, and unsafe URLs via an inert template', async () => {
    const createElementSpy = vi.spyOn(document, 'createElement');
    const host = document.createElement('div');
    document.body.append(host);

    const malicious = [
      '# Safety check',
      '',
      '<script>window.__xss = true;</script>',
      '<iframe src="https://evil.example"></iframe>',
      '<video src="https://evil.example/x.mp4" poster="https://evil.example/p.png"></video>',
      '<audio src="https://evil.example/x.mp3"></audio>',
      '<map name="m"><area href="https://evil.example" alt="a"></map>',
      '<img src="x" srcset="https://evil.example/2x.png 2x" onerror="window.__xss = true">',
      '<img src="data:image/svg+xml,<svg onload=alert(1)>">',
      '<img src="//evil.example/pixel.png">',
      '<img src="/\\evil.example/pixel.png">',
      '<img src="\\/evil.example/pixel.png">',
      '<img src="\\\\evil.example/pixel.png">',
      '<img src="/reference-images/widgets/counter.png" alt="ok">',
      '<a href="javascript:alert(1)">js link</a>',
      '<a href="data:text/html,<script>alert(1)</script>">data link</a>',
      '<a href="/\\evil.example/a">bs1</a>',
      '<a href="\\/evil.example/a">bs2</a>',
      '<a href="\\\\evil.example/a">bs3</a>',
      '<div onclick="alert(1)" id="clobber">safe text</div>',
      '<form action="https://evil.example"><input name="x"><button>go</button></form>',
    ].join('\n');

    await renderReferenceMarkdown(host, malicious);

    // Parsed through an inert <template> before moving nodes into the live DOM.
    expect(createElementSpy).toHaveBeenCalledWith('template');

    expect(host.querySelector('script')).toBeNull();
    expect(host.querySelector('iframe')).toBeNull();
    expect(host.querySelector('video, audio, source, input, button, area, map, form')).toBeNull();
    expect(host.querySelector('[onerror], [onclick], [srcset]')).toBeNull();
    // Arbitrary non-heading `id` is stripped by Sanitizer (preventing DOM clobbering).
    expect(host.querySelector('#clobber')).toBeNull();

    const links = Array.from(host.querySelectorAll('a'));
    for (const a of links) {
      const href = a.getAttribute('href') ?? '';
      expect(href.toLowerCase()).not.toContain('javascript:');
      expect(href.toLowerCase()).not.toContain('data:');
      expect(href).not.toContain('evil.example');
    }

    const imgs = Array.from(host.querySelectorAll('img'));
    const srcs = imgs.map(i => i.getAttribute('src')).filter(Boolean);
    expect(srcs).toEqual(['x', '/reference-images/widgets/counter.png']);
    expect((window as { __xss?: boolean }).__xss).toBeUndefined();
  });

  it('validates hrefs and image sources strictly, including backslash protocol-relative URLs', () => {
    expect(classifyReferenceHref('#device-info-options')).toEqual({
      kind: 'hash',
      hash: 'device-info-options',
    });
    expect(classifyReferenceHref('?page=widgets#widget-model')).toEqual({
      kind: 'page',
      pageId: 'widgets',
      hash: 'widget-model',
    });
    expect(classifyReferenceHref('https://ganymede-server.com/docs')).toEqual({
      kind: 'external',
      url: 'https://ganymede-server.com/docs',
    });
    expect(classifyReferenceHref('javascript:alert(1)')).toBeNull();
    expect(classifyReferenceHref('//evil.example/a')).toBeNull();
    expect(classifyReferenceHref('/\\evil.example/a')).toBeNull();
    expect(classifyReferenceHref('\\/evil.example/a')).toBeNull();
    expect(classifyReferenceHref('\\\\evil.example/a')).toBeNull();
    expect(classifyReferenceHref('https://ok.test/\nboom')).toBeNull();

    expect(isSafeReferenceImageSrc('/reference-images/widgets/counter.png')).toBe(true);
    expect(isSafeReferenceImageSrc('reference-images/widgets/counter.png')).toBe(true);
    expect(isSafeReferenceImageSrc('data:image/png;base64,iVBORw0KGgo=')).toBe(true);
    expect(isSafeReferenceImageSrc('data:image/svg+xml;base64,PHN2Zz4=')).toBe(false);
    expect(isSafeReferenceImageSrc('javascript:alert(1)')).toBe(false);
    expect(isSafeReferenceImageSrc('//evil.example/x.png')).toBe(false);
    expect(isSafeReferenceImageSrc('/\\evil.example/x.png')).toBe(false);
    expect(isSafeReferenceImageSrc('\\/evil.example/x.png')).toBe(false);
    expect(isSafeReferenceImageSrc('\\\\evil.example/x.png')).toBe(false);
  });

  it('keeps plain sanitized code instead of failing when a syntax grammar fails to load', async () => {
    const orig = EditorLanguageRegistry.prototype.getLanguage;
    vi.spyOn(EditorLanguageRegistry.prototype, 'getLanguage').mockImplementation(function (
      this: EditorLanguageRegistry,
      spec,
    ) {
      const name = typeof spec === 'string' ? spec : spec.name;
      if (name.toLowerCase() === 'python') {
        return Promise.reject(new Error('grammar load failed'));
      }
      return orig.call(this, spec);
    });
    const host = document.createElement('div');
    document.body.append(host);

    await renderReferenceMarkdown(
      host,
      '# Heading\n\n```python\nprint("hello")\n```\n\n```ts\nconst x = 1;\n```\n',
    );

    expect(host.querySelector('h1')?.textContent).toBe('Heading');
    expect(host.querySelector('pre > code.language-python')?.textContent?.trim()).toBe(
      'print("hello")',
    );
    expect(host.querySelectorAll('pre > code.language-ts span').length).toBeGreaterThan(0);
  });

  it('round-trips percent-encoded fragment links without double-decoding', async () => {
    const host = document.createElement('div');
    document.body.append(host);

    await renderReferenceMarkdown(host, '[percent](#a%2520b)\n');
    const link = host.querySelector<HTMLAnchorElement>('a');
    expect(link?.getAttribute('href')).toBe('#a%2520b');
  });
});

describe('bundled virtual:reference-docs', () => {
  it('exposes the device reference page through the Vite virtual module', () => {
    const device = bundledPages.find(p => p.id === 'device');
    expect(device).toBeDefined();
    expect(device!.markdown).toContain('# `device` reference');
  });
});

describe('theme resolution and live sync', () => {
  it('prioritizes ?theme= over localStorage and falls back to prefers-color-scheme', () => {
    expect(
      resolveReferenceTheme({ search: '?theme=dark', stored: 'light', prefersDark: false }),
    ).toEqual({ choice: 'dark', resolved: 'dark' });
    expect(
      resolveReferenceTheme({ search: '?theme=light', stored: 'dark', prefersDark: true }),
    ).toEqual({ choice: 'light', resolved: 'light' });
    expect(resolveReferenceTheme({ search: '', stored: 'dark', prefersDark: false })).toEqual({
      choice: 'dark',
      resolved: 'dark',
    });
    expect(
      resolveReferenceTheme({ search: '?theme=auto', stored: 'dark', prefersDark: true }),
    ).toEqual({ choice: 'auto', resolved: 'dark' });
    expect(resolveReferenceTheme({ search: '', stored: null, prefersDark: false })).toEqual({
      choice: 'auto',
      resolved: 'light',
    });
  });

  it('applies light/dark variables and reacts to matchMedia and ganymede-theme events', () => {
    let matches = false;
    const listeners = new Set<() => void>();
    vi.spyOn(window, 'matchMedia').mockImplementation(
      media =>
        ({
          media,
          get matches() {
            return matches;
          },
          addEventListener: (_: string, fn: () => void) => listeners.add(fn),
          removeEventListener: (_: string, fn: () => void) => listeners.delete(fn),
          addListener() {},
          removeListener() {},
          dispatchEvent: () => true,
          onchange: null,
        }) as unknown as MediaQueryList,
    );

    const handle = installReferenceTheme(document, window, {
      light: ':root { --jp-test: light; }',
      dark: ':root { --jp-test: dark; }',
    });
    cleanups.push(() => handle.dispose());

    expect(document.documentElement.dataset.theme).toBe('light');
    expect(document.body.dataset.jpThemeName).toBe('JupyterLab Light');
    expect(document.head.querySelector('style[data-reference-theme]')?.textContent).toContain(
      'light',
    );

    matches = true;
    for (const fn of listeners) fn();
    expect(document.documentElement.dataset.theme).toBe('dark');
    expect(document.body.dataset.jpThemeName).toBe('JupyterLab Dark');

    window.dispatchEvent(new CustomEvent('ganymede-theme', { detail: 'light' }));
    expect(document.documentElement.dataset.theme).toBe('light');
    expect(document.body.dataset.jpThemeLight).toBe('true');
  });

  it('syncs curated themes and appearance overrides via window.ganymedeTheme and window.ganymedeSetTheme', () => {
    let matches = false;
    const listeners = new Set<() => void>();
    vi.spyOn(window, 'matchMedia').mockImplementation(
      media =>
        ({
          media,
          get matches() {
            return matches;
          },
          addEventListener: (_: string, fn: () => void) => listeners.add(fn),
          removeEventListener: (_: string, fn: () => void) => listeners.delete(fn),
          addListener() {},
          removeListener() {},
          dispatchEvent: () => true,
          onchange: null,
        }) as unknown as MediaQueryList,
    );

    window.ganymedeTheme = { theme: 'nord', appearance: 'dark' };
    cleanups.push(() => {
      delete window.ganymedeTheme;
    });

    const handle = installReferenceTheme(document, window, {
      light: ':root { --jp-test: light; }',
      dark: ':root { --jp-test: dark; }',
    });
    cleanups.push(() => handle.dispose());

    expect(document.documentElement.dataset.theme).toBe('dark');
    expect(document.documentElement.dataset.scheme).toBe('dark');
    expect(document.documentElement.dataset.appTheme).toBe('nord');
    expect(document.body.dataset.jpThemeName).toBe('JupyterLab Dark');
    expect(document.documentElement.style.getPropertyValue('--window-bg')).toBe(
      catalogTheme('nord')!.dark.page.windowBg,
    );

    // Live switch to Solarized Light from the Apple app bridge.
    window.ganymedeSetTheme?.({ theme: 'solarized', appearance: 'light' });
    expect(document.documentElement.dataset.theme).toBe('light');
    expect(document.documentElement.dataset.appTheme).toBe('solarized');
    expect(document.body.dataset.jpThemeLight).toBe('true');
    expect(document.documentElement.style.getPropertyValue('--window-bg')).toBe(
      catalogTheme('solarized')!.light.page.windowBg,
    );

    // Switch appearance back to System and toggle prefers-color-scheme.
    window.ganymedeSetTheme?.({ theme: 'tahoe', appearance: 'system' });
    expect(document.documentElement.dataset.theme).toBe('light');
    expect(document.documentElement.dataset.appTheme).toBe('tahoe');
    matches = true;
    for (const fn of listeners) fn();
    expect(document.documentElement.dataset.theme).toBe('dark');
    expect(document.documentElement.dataset.appTheme).toBe('tahoe');
  });

  it('picks up browser curated theme from localStorage[ganymede-ui:theme] and reacts to storage events', () => {
    window.localStorage.setItem(
      APP_THEME_STORAGE_KEY,
      JSON.stringify({ theme: 'solarized', appearance: 'dark' }),
    );
    cleanups.push(() => window.localStorage.removeItem(APP_THEME_STORAGE_KEY));

    const handle = installReferenceTheme(document, window, {
      light: ':root { --jp-test: light; }',
      dark: ':root { --jp-test: dark; }',
    });
    cleanups.push(() => handle.dispose());

    expect(document.documentElement.dataset.theme).toBe('dark');
    expect(document.documentElement.dataset.appTheme).toBe('solarized');
    expect(document.documentElement.style.getPropertyValue('--window-bg')).toBe(
      catalogTheme('solarized')!.dark.page.windowBg,
    );
    expect(document.documentElement.style.getPropertyValue('--jp-mirror-editor-number-color')).toBe(
      catalogTheme('solarized')!.dark.page.editorNumber,
    );

    // Cross-tab update via StorageEvent on ganymede-ui:theme updates theme & editor-number token.
    window.localStorage.setItem(
      APP_THEME_STORAGE_KEY,
      JSON.stringify({ theme: 'nord', appearance: 'light' }),
    );
    window.dispatchEvent(new StorageEvent('storage', { key: APP_THEME_STORAGE_KEY }));

    expect(document.documentElement.dataset.theme).toBe('light');
    expect(document.documentElement.dataset.appTheme).toBe('nord');
    expect(document.documentElement.style.getPropertyValue('--window-bg')).toBe(
      catalogTheme('nord')!.light.page.windowBg,
    );
    expect(document.documentElement.style.getPropertyValue('--jp-mirror-editor-number-color')).toBe(
      catalogTheme('nord')!.light.page.editorNumber,
    );
  });

  it('takes the scheme and theme id its parent sent, and ignores storage, framed by the app (#1178)', () => {
    window.localStorage.setItem(
      APP_THEME_STORAGE_KEY,
      JSON.stringify({ theme: 'solarized', appearance: 'light' }),
    );
    cleanups.push(() => window.localStorage.removeItem(APP_THEME_STORAGE_KEY));
    const stylesheets = {
      light: ':root { --jp-test: light; }',
      dark: ':root { --jp-test: dark; }',
    };

    // A frame of the app: its `parent` is the app's window. Its stored theme is light.
    const iframe = document.createElement('iframe');
    document.body.append(iframe);
    cleanups.push(() => iframe.remove());
    const win = iframe.contentWindow!;
    const doc = iframe.contentDocument!;
    expect(win.parent).not.toBe(win);
    const framed = installReferenceTheme(doc, win, stylesheets);
    cleanups.push(() => framed.dispose());
    expect(doc.documentElement.dataset.theme).toBe('light');
    expect(doc.documentElement.dataset.appTheme).toBe('solarized');

    // The app went dark with Nord: the scheme and the id arrive together.
    win.dispatchEvent(
      new CustomEvent('ganymede-theme', { detail: { scheme: 'dark', theme: 'nord' } }),
    );
    expect(doc.documentElement.dataset.theme).toBe('dark');
    expect(doc.documentElement.dataset.appTheme).toBe('nord');
    expect(doc.documentElement.style.getPropertyValue('--window-bg')).toBe(
      catalogTheme('nord')!.dark.page.windowBg,
    );

    // Another tab stores another theme: not the app's, so not the frame's.
    window.localStorage.setItem(
      APP_THEME_STORAGE_KEY,
      JSON.stringify({ theme: 'solarized', appearance: 'light' }),
    );
    win.dispatchEvent(new StorageEvent('storage', { key: APP_THEME_STORAGE_KEY }));
    win.dispatchEvent(new StorageEvent('storage', { key: null }));
    expect(doc.documentElement.dataset.theme).toBe('dark');
    expect(doc.documentElement.dataset.appTheme).toBe('nord');

    // An id the catalog lacks, or a bare scheme, leaves the id as it was.
    win.dispatchEvent(
      new CustomEvent('ganymede-theme', { detail: { scheme: 'light', theme: 'nope' } }),
    );
    expect(doc.documentElement.dataset.theme).toBe('light');
    expect(doc.documentElement.dataset.appTheme).toBe('nord');
    win.dispatchEvent(new CustomEvent('ganymede-theme', { detail: 'dark' }));
    expect(doc.documentElement.dataset.theme).toBe('dark');
    expect(doc.documentElement.dataset.appTheme).toBe('nord');

    // A page that is not framed falls back to what it reads, as it always did.
    const top = installReferenceTheme(document, window, stylesheets);
    cleanups.push(() => top.dispose());
    window.dispatchEvent(new CustomEvent('ganymede-theme', { detail: 'dark' }));
    expect(document.documentElement.dataset.theme).toBe('dark');
    window.dispatchEvent(new StorageEvent('storage', { key: APP_THEME_STORAGE_KEY }));
    expect(document.documentElement.dataset.theme).toBe('light');
    expect(document.documentElement.dataset.appTheme).toBe('solarized');
  });

  it('syncs meta[name=theme-color] for system and forced appearances and cleans up on dispose()', () => {
    const lightMeta = document.createElement('meta');
    lightMeta.name = 'theme-color';
    lightMeta.setAttribute('media', '(prefers-color-scheme: light)');
    lightMeta.content = '#000000';
    const darkMeta = document.createElement('meta');
    darkMeta.name = 'theme-color';
    darkMeta.setAttribute('media', '(prefers-color-scheme: dark)');
    darkMeta.content = '#000000';
    const plainMeta = document.createElement('meta');
    plainMeta.name = 'theme-color';
    plainMeta.content = '#000000';
    document.head.append(lightMeta, darkMeta, plainMeta);
    cleanups.push(() => {
      lightMeta.remove();
      darkMeta.remove();
      plainMeta.remove();
    });

    const previousSetter = vi.fn();
    window.ganymedeSetTheme = previousSetter;
    window.ganymedeTheme = { theme: 'nord', appearance: 'system' };
    cleanups.push(() => {
      delete window.ganymedeTheme;
      delete window.ganymedeSetTheme;
    });

    const handle = installReferenceTheme(document, window, {
      light: ':root { --jp-test: light; }',
      dark: ':root { --jp-test: dark; }',
    });

    expect(window.ganymedeSetTheme).not.toBe(previousSetter);
    // System appearance: light/dark media metas each take their matching variant bg.
    expect(lightMeta.content).toBe(catalogTheme('nord')!.light.page.windowBg);
    expect(darkMeta.content).toBe(catalogTheme('nord')!.dark.page.windowBg);
    expect(plainMeta.content).toBe(catalogTheme('nord')!.light.page.windowBg);
    expect(document.documentElement.style.getPropertyValue('--jp-mirror-editor-number-color')).toBe(
      catalogTheme('nord')!.light.page.editorNumber,
    );

    // Forced appearance: every theme-color meta takes the forced variant bg.
    window.ganymedeSetTheme?.({ theme: 'solarized', appearance: 'dark' });
    expect(lightMeta.content).toBe(catalogTheme('solarized')!.dark.page.windowBg);
    expect(darkMeta.content).toBe(catalogTheme('solarized')!.dark.page.windowBg);
    expect(plainMeta.content).toBe(catalogTheme('solarized')!.dark.page.windowBg);
    expect(document.documentElement.style.getPropertyValue('--jp-mirror-editor-number-color')).toBe(
      catalogTheme('solarized')!.dark.page.editorNumber,
    );

    // dispose() restores prior ganymedeSetTheme and strips inline tokens and data attributes.
    handle.dispose();
    expect(window.ganymedeSetTheme).toBe(previousSetter);
    expect(document.documentElement.dataset.appTheme).toBeUndefined();
    expect(document.documentElement.dataset.scheme).toBeUndefined();
    expect(document.documentElement.style.getPropertyValue('--window-bg')).toBe('');
    expect(document.documentElement.style.getPropertyValue('--jp-mirror-editor-number-color')).toBe(
      '',
    );
    expect(document.head.querySelector('style[data-reference-theme]')).toBeNull();

    // When no prior ganymedeSetTheme existed, dispose() deletes the property cleanly.
    delete window.ganymedeSetTheme;
    const second = installReferenceTheme(document, window, {
      light: ':root { --jp-test: light; }',
      dark: ':root { --jp-test: dark; }',
    });
    expect(window.ganymedeSetTheme).toBeTypeOf('function');
    second.dispose();
    expect(window.ganymedeSetTheme).toBeUndefined();
    expect('ganymedeSetTheme' in window).toBe(false);
  });
});

describe('Insert in the browser web app’s frame (#1178)', () => {
  /** A page framed by `parent`, as far as `frameExamplePost` can tell. */
  const framedBy = (parent: unknown): Window =>
    ({ parent, location: { origin: 'https://app.test' } }) as unknown as Window;
  const sameOriginParent = () => ({
    location: { origin: 'https://app.test' },
    postMessage: vi.fn(),
  });

  afterEach(() => {
    delete (globalThis as { webkit?: unknown }).webkit;
    vi.restoreAllMocks();
  });

  it('posts to a same-origin parent, to this page’s own origin', () => {
    const parent = sameOriginParent();
    const post = frameExamplePost(framedBy(parent));
    expect(post).toBeTypeOf('function');
    post!({ action: 'insert', code: 'go()', language: 'typescript' });
    expect(parent.postMessage).toHaveBeenCalledWith(
      {
        type: 'ganymede-reference-example',
        action: 'insert',
        code: 'go()',
        language: 'typescript',
      },
      'https://app.test',
    );
  });

  it('does nothing when the page is not framed', () => {
    const win = { location: { origin: 'https://app.test' } } as { parent?: unknown } as Window;
    (win as unknown as { parent: unknown }).parent = win;
    expect(frameExamplePost(win)).toBeUndefined();
    // The test window itself is a top-level page.
    expect(frameExamplePost()).toBeUndefined();
  });

  it('does nothing when the parent is on another origin, or cannot be read', () => {
    const other = { location: { origin: 'https://elsewhere.test' }, postMessage: vi.fn() };
    expect(frameExamplePost(framedBy(other))).toBeUndefined();
    const opaque = {
      get location(): never {
        throw new DOMException('Blocked a frame', 'SecurityError');
      },
      postMessage: vi.fn(),
    };
    expect(frameExamplePost(framedBy(opaque))).toBeUndefined();
    expect(opaque.postMessage).not.toHaveBeenCalled();
  });

  describe('exampleActions', () => {
    const host = () => {
      const el = document.createElement('div');
      el.innerHTML = '<pre><code class="language-ts">go()\n</code></pre>';
      document.body.append(el);
      return el;
    };
    const buttons = (el: HTMLElement) =>
      Array.from(el.querySelectorAll<HTMLButtonElement>('.ref-example-actions button'));

    const frameThisWindow = (parent: unknown) =>
      vi.spyOn(window, 'parent', 'get').mockReturnValue(parent as Window);

    it('framed: Insert posts to the parent, disabled until the parent enables it, and Copy stays on the clipboard', async () => {
      const parent = {
        location: { origin: window.location.origin },
        postMessage: vi.fn(),
      };
      frameThisWindow(parent);
      const writeText = vi.fn(async () => {});
      Object.defineProperty(navigator, 'clipboard', { configurable: true, value: { writeText } });

      const el = host();
      exampleActions(el);
      const [copy, insert] = buttons(el);
      expect(insert!.textContent).toBe('Insert into notebook');
      expect(insert!.disabled).toBe(true);

      copy!.click();
      expect(writeText).toHaveBeenCalledWith('go()');
      expect(parent.postMessage).not.toHaveBeenCalled();

      window.__ganymedeReference!.setInsertEnabled(true);
      expect(insert!.disabled).toBe(false);
      insert!.click();
      expect(parent.postMessage).toHaveBeenCalledWith(
        expect.objectContaining({
          type: 'ganymede-reference-example',
          action: 'insert',
          code: 'go()',
          language: 'typescript',
        }),
        window.location.origin,
      );
      await expect.poll(() => copy!.textContent).toBe('Copied');
    });

    it('a top-level page in a browser offers Copy alone', () => {
      const el = host();
      exampleActions(el);
      expect(buttons(el).map(b => b.textContent)).toEqual(['Copy']);
    });

    it('with the app’s webkit handler, the app takes both and the parent gets nothing', () => {
      const parent = { location: { origin: window.location.origin }, postMessage: vi.fn() };
      frameThisWindow(parent);
      const handler = { postMessage: vi.fn() };
      (globalThis as { webkit?: unknown }).webkit = {
        messageHandlers: { referenceExample: handler },
      };

      const el = host();
      exampleActions(el);
      const [copy, insert] = buttons(el);
      window.__ganymedeReference!.setInsertEnabled(true);
      copy!.click();
      insert!.click();
      expect(handler.postMessage).toHaveBeenNthCalledWith(1, {
        action: 'copy',
        code: 'go()',
        language: 'typescript',
      });
      expect(handler.postMessage).toHaveBeenNthCalledWith(
        2,
        expect.objectContaining({ action: 'insert', code: 'go()', language: 'typescript' }),
      );
      expect(parent.postMessage).not.toHaveBeenCalled();
    });

    it('tells a framed parent which page it shows once it has rendered', async () => {
      const parent = { location: { origin: window.location.origin }, postMessage: vi.fn() };
      frameThisWindow(parent);
      const root = document.createElement('div');
      document.body.append(root);
      const pages: ReferencePage[] = [
        {
          id: 'a',
          label: 'A',
          title: 'A',
          packageName: 'p',
          packageVersion: '1.0.0',
          markdown: '# A',
        },
        {
          id: 'b',
          label: 'B',
          title: 'B',
          packageName: 'p',
          packageVersion: '1.0.0',
          markdown: '# B',
        },
      ];
      const renderMarkdown = async (doc: Document, markdown: string) => {
        const fragment = doc.createDocumentFragment();
        fragment.append(doc.createTextNode(markdown));
        return { fragment, headings: [] };
      };
      const app = mountReferenceApp(root, pages, { renderMarkdown });
      cleanups.push(() => app.dispose());
      await app.ready;
      expect(parent.postMessage).toHaveBeenLastCalledWith(
        { type: 'ganymede-reference-page', page: 'a' },
        window.location.origin,
      );
      await app.selectPage('b');
      expect(parent.postMessage).toHaveBeenLastCalledWith(
        { type: 'ganymede-reference-page', page: 'b' },
        window.location.origin,
      );

      // A page already drawn (a heading link on it) says so too: the cached path.
      parent.postMessage.mockClear();
      await app.selectPage('b', 'top');
      expect(parent.postMessage).toHaveBeenCalledTimes(1);
      expect(parent.postMessage).toHaveBeenCalledWith(
        { type: 'ganymede-reference-page', page: 'b' },
        window.location.origin,
      );
    });

    it('framed: a page switch replaces the frame’s history entry, so Back after Close leaves none behind', async () => {
      const parent = { location: { origin: window.location.origin }, postMessage: vi.fn() };
      const framed = frameThisWindow(parent);
      const pages: ReferencePage[] = ['a', 'b'].map(id => ({
        id,
        label: id,
        title: id,
        packageName: 'p',
        packageVersion: '1.0.0',
        markdown: `# ${id}`,
      }));
      const root = document.createElement('div');
      document.body.append(root);
      const push = vi.spyOn(window.history, 'pushState');
      const replace = vi.spyOn(window.history, 'replaceState');
      const app = mountReferenceApp(root, pages);
      cleanups.push(() => app.dispose());
      await app.ready;
      replace.mockClear();
      await app.selectPage('b', '', { pushHistory: true });
      expect(push).not.toHaveBeenCalled();
      expect(replace).toHaveBeenCalledTimes(1);
      expect(window.location.search).toContain('page=b');

      // Top level, the same switch still adds an entry (the apps' tabs, a plain browser).
      framed.mockRestore();
      await app.selectPage('a', '', { pushHistory: true });
      expect(push).toHaveBeenCalledTimes(1);
    });
  });
});

describe('mountReferenceApp navigation and filtering', () => {
  const samplePages: ReferencePage[] = [
    {
      id: 'jupyter',
      label: 'jupyter',
      title: 'jupyter reference',
      packageName: '@tlockney/cdp-kernel',
      packageVersion: '0.18.0',
      markdown: [
        '# `jupyter` reference',
        '',
        'See [widget model](?page=widgets#widget-model).',
        '',
        '## `jupyter`',
        '',
        '### `jupyter.display(obj, options?)`',
        '',
        'Show a value.',
      ].join('\n'),
    },
    {
      id: 'widgets',
      label: 'Widgets & comms',
      title: 'Widgets and comms reference',
      packageName: '@tlockney/cdp-kernel',
      packageVersion: '0.18.0',
      markdown: [
        '# Widgets and comms reference',
        '',
        '## Widget model',
        '',
        '### `widget.get(key)`',
        '',
        'Reads state.',
      ].join('\n'),
    },
    {
      id: 'device',
      label: 'device',
      title: 'device reference',
      packageName: '@tlockney/ganymede-device',
      packageVersion: '0.0.0',
      markdown: [
        '# `device` reference',
        '',
        '## `device`',
        '',
        '### `device.info(options?)`',
        '',
        'Reads host state.',
      ].join('\n'),
    },
  ];

  it('deep-links to bare #device-info-options, ?page=widgets#widget-model, and #widgets/widget-model', () => {
    const headingsByPage = new Map(
      samplePages.map(p => [p.id, extractMarkdownHeadings(p.markdown)]),
    );
    expect(parseReferenceLocation(samplePages, '', '#device-info-options', headingsByPage)).toEqual(
      { pageId: 'device', hash: 'device-info-options' },
    );
    expect(
      parseReferenceLocation(samplePages, '?page=widgets', '#widget-model', headingsByPage),
    ).toEqual({ pageId: 'widgets', hash: 'widget-model' });
    expect(
      parseReferenceLocation(samplePages, '', '#widgets/widget-model', headingsByPage),
    ).toEqual({ pageId: 'widgets', hash: 'widget-model' });
  });

  it('switches pages via cross-page links and tabs, filters across pages, and preserves theme query', async () => {
    window.history.replaceState(null, '', '/reference.html?theme=dark#device-info-options');
    const root = document.createElement('div');
    document.body.append(root);

    const app = mountReferenceApp(root, samplePages);
    cleanups.push(() => app.dispose());
    await app.ready;

    // Bare #device-info-options selected the device page directly.
    expect(document.title).toBe('device reference — Ganymede');
    expect(root.querySelector('a.ref-page-tab.active')?.getAttribute('data-page-id')).toBe(
      'device',
    );
    expect(root.querySelector('h3#device-info-options')).not.toBeNull();

    // Switch to jupyter, then click the cross-page link to widgets#widget-model.
    await app.selectPage('jupyter', '', { pushHistory: true });
    expect(window.location.search).toContain('theme=dark');
    expect(window.location.search).toContain('page=jupyter');

    const crossLink = root.querySelector<HTMLAnchorElement>('a[data-ref-page="widgets"]');
    expect(crossLink).not.toBeNull();
    crossLink!.click();
    await expect.poll(() => root.querySelector('h2#widget-model')).not.toBeNull();
    expect(window.location.search).toContain('page=widgets');
    expect(window.location.hash).toBe('#widget-model');

    // Filtering finds methods across all bundled pages.
    const search = root.querySelector<HTMLInputElement>('input.ref-search')!;
    search.value = 'device.info';
    search.dispatchEvent(new Event('input', { bubbles: true }));
    const results = Array.from(root.querySelectorAll<HTMLAnchorElement>('a.ref-toc-link'));
    expect(results).toHaveLength(1);
    expect(results[0]!.dataset.tocPage).toBe('device');
    expect(results[0]!.dataset.tocHash).toBe('device-info-options');

    // Escape clears the filter query.
    search.focus();
    document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }));
    expect(search.value).toBe('');
  });

  it('prevents a slow earlier page render from overwriting a faster subsequent switch', async () => {
    window.history.replaceState(null, '', '/reference.html?page=jupyter');
    const root = document.createElement('div');
    document.body.append(root);

    const gates = new Map<string, () => void>();
    const controlledRender = async (doc: Document, markdown: string) => {
      const rendered = await renderReferenceFragment(doc, markdown);
      const key = rendered.headings[0]?.id ?? markdown;
      await new Promise<void>(resolve => {
        gates.set(key, resolve);
      });
      return rendered;
    };

    const app = mountReferenceApp(root, samplePages, { renderMarkdown: controlledRender });
    cleanups.push(() => app.dispose());

    // Wait for initial jupyter render to reach its gate, then switch immediately to device.
    await expect.poll(() => gates.has('jupyter-reference')).toBe(true);
    const deviceDone = app.selectPage('device', 'device-info-options', { pushHistory: true });
    await expect.poll(() => gates.has('device-reference')).toBe(true);

    // Resolve the faster device render first so it commits to the article.
    gates.get('device-reference')!();
    await deviceDone;
    expect(root.querySelector('h3#device-info-options')).not.toBeNull();
    expect(root.querySelector('h3#jupyter-display-obj-options')).toBeNull();

    // Now resolve the slow earlier jupyter render: it must NOT overwrite device!
    gates.get('jupyter-reference')!();
    await app.ready;
    expect(root.querySelector('h3#device-info-options')).not.toBeNull();
    expect(root.querySelector('h3#jupyter-display-obj-options')).toBeNull();
  });

  it('coalesces back-to-back popstate and hashchange during cross-page navigation and scrolls to the hash', async () => {
    window.history.replaceState(null, '', '/reference.html?page=device');
    const root = document.createElement('div');
    document.body.append(root);

    let renderCount = 0;
    let releaseWidgets: (() => void) | undefined;
    const controlledRender = async (doc: Document, markdown: string) => {
      renderCount++;
      const rendered = await renderReferenceFragment(doc, markdown);
      if (rendered.headings[0]?.id === 'widgets-and-comms-reference') {
        await new Promise<void>(resolve => {
          releaseWidgets = resolve;
        });
      }
      return rendered;
    };

    const app = mountReferenceApp(root, samplePages, { renderMarkdown: controlledRender });
    cleanups.push(() => app.dispose());
    await app.ready;
    expect(root.querySelector('h3#device-info-options')).not.toBeNull();
    expect(renderCount).toBe(1);

    const scrolled: string[] = [];
    const origScroll = HTMLElement.prototype.scrollIntoView;
    HTMLElement.prototype.scrollIntoView = function (this: HTMLElement) {
      scrolled.push(this.id);
    };
    cleanups.push(() => {
      HTMLElement.prototype.scrollIntoView = origScroll;
    });

    // Simulate Back/Forward navigating to widgets#widget-model with popstate + hashchange firing back-to-back.
    window.history.replaceState(null, '', '/reference.html?page=widgets#widget-model');
    window.dispatchEvent(new PopStateEvent('popstate'));
    await expect.poll(() => releaseWidgets).toBeDefined();
    window.dispatchEvent(new HashChangeEvent('hashchange'));

    // hashchange coalesced onto the in-flight render (did not cancel or trigger a second render).
    expect(renderCount).toBe(2);

    releaseWidgets!();
    await expect.poll(() => root.querySelector('h2#widget-model')).not.toBeNull();
    expect(scrolled).toContain('widget-model');
    expect(root.querySelector('a.ref-toc-link.active')?.getAttribute('data-toc-hash')).toBe(
      'widget-model',
    );
  });
});

describe('exampleActions (#1186)', () => {
  const example = (html: string): HTMLElement => {
    const host = document.createElement('div');
    host.innerHTML = html;
    document.body.append(host);
    return host;
  };

  const groups = (host: HTMLElement): Element[] =>
    Array.from(host.querySelectorAll('.ref-example-actions'));

  const button = (group: Element, text: string): HTMLButtonElement => {
    const found = Array.from(group.querySelectorAll('button')).find(b => b.textContent === text);
    if (!found) throw new Error(`no ${JSON.stringify(text)} button`);
    return found;
  };

  it('adds Copy and Insert buttons to every code block, with its code and language', () => {
    const host = example(
      [
        '<pre><code class="language-python">jupyter.display(1)',
        '</code></pre>',
        '<pre><code>plain()',
        '</code></pre>',
        '<pre><code class="language-js">log()',
        '</code></pre>',
      ].join('\n'),
    );
    const post = vi.fn();
    exampleActions(host, post);

    const actionGroups = groups(host);
    expect(actionGroups).toHaveLength(3);
    for (const group of actionGroups) {
      expect(group.querySelectorAll('button')).toHaveLength(2);
    }

    button(actionGroups[0]!, 'Copy').click();
    expect(post).toHaveBeenCalledWith({
      action: 'copy',
      code: 'jupyter.display(1)',
      language: 'python',
    });

    // A fence with no language is TypeScript, the reference's own examples.
    button(actionGroups[1]!, 'Copy').click();
    expect(post).toHaveBeenLastCalledWith({
      action: 'copy',
      code: 'plain()',
      language: 'typescript',
    });

    // The examples' short fence names travel as the names kernels report.
    button(actionGroups[2]!, 'Copy').click();
    expect(post).toHaveBeenLastCalledWith({
      action: 'copy',
      code: 'log()',
      language: 'javascript',
    });
  });

  it('shows Copied for a moment after an app-handled copy', () => {
    vi.useFakeTimers();
    try {
      const host = example('<pre><code class="language-ts">x()\n</code></pre>');
      exampleActions(host, vi.fn());
      const copy = button(groups(host)[0]!, 'Copy');

      copy.click();
      expect(copy.textContent).toBe('Copied');
      expect(copy.getAttribute('aria-label')).toBeNull();

      vi.advanceTimersByTime(COPY_RESET_MS - 1);
      expect(copy.textContent).toBe('Copied');
      vi.advanceTimersByTime(1);
      expect(copy.textContent).toBe('Copy');
    } finally {
      vi.useRealTimers();
    }
  });

  it('posts insert and stays disabled until the app enables inserting', () => {
    const host = example('<pre><code class="language-ts">go()\n</code></pre>');
    const post = vi.fn();
    exampleActions(host, post);

    const insert = button(groups(host)[0]!, 'Insert into notebook');
    expect(insert.disabled).toBe(true);
    expect(insert.title).toBe('Open a TypeScript notebook to insert');
    insert.click();
    expect(post).not.toHaveBeenCalled();

    window.__ganymedeReference!.setInsertEnabled(true);
    expect(insert.disabled).toBe(false);
    expect(insert.title).toBe('');
    insert.click();
    expect(post).toHaveBeenCalledWith(
      expect.objectContaining({ action: 'insert', code: 'go()', language: 'typescript' }),
    );
    const sent = post.mock.calls[0]![0] as { request?: unknown };
    expect(typeof sent.request).toBe('number');
  });

  it('shows why Insert is disabled as text a touch user can see (#1211)', () => {
    const host = example('<pre><code class="language-ts">go()\n</code></pre>');
    exampleActions(host, vi.fn());
    window.__ganymedeReference!.setInsertEnabled(false);

    const group = groups(host)[0]!;
    const insert = button(group, 'Insert into notebook');
    const hint = group.querySelector<HTMLElement>('.ref-example-hint');
    expect(hint?.textContent).toBe('Open a TypeScript notebook to insert');
    expect(hint?.hidden).toBe(false);
    // Screen readers hear the reason with the button.
    expect(insert.getAttribute('aria-describedby')).toBe(hint!.id);

    window.__ganymedeReference!.setInsertEnabled(true);
    expect(hint!.hidden).toBe(true);
    expect(insert.hasAttribute('aria-describedby')).toBe(false);

    window.__ganymedeReference!.setInsertEnabled(false);
    expect(hint!.hidden).toBe(false);
  });

  it('shows the host-given reason, on buttons that exist and later ones, until cleared (#1211)', () => {
    const host = example('<pre><code class="language-ts">go()\n</code></pre>');
    exampleActions(host, vi.fn());
    const bridge = window.__ganymedeReference!;

    bridge.setInsertEnabled(false, "Insert isn't available here yet");
    const first = groups(host)[0]!;
    const hint = first.querySelector<HTMLElement>('.ref-example-hint')!;
    expect(hint.textContent).toBe("Insert isn't available here yet");
    expect(hint.hidden).toBe(false);
    expect(button(first, 'Insert into notebook').title).toBe("Insert isn't available here yet");

    // A button made after the app spoke gets the same reason.
    const later = example('<pre><code class="language-ts">more()\n</code></pre>');
    exampleActions(later, vi.fn());
    const laterGroup = groups(later)[0]!;
    expect(laterGroup.querySelector('.ref-example-hint')?.textContent).toBe(
      "Insert isn't available here yet",
    );
    expect(button(laterGroup, 'Insert into notebook').title).toBe(
      "Insert isn't available here yet",
    );

    // Enabled, then disabled again without a reason: the default returns.
    bridge.setInsertEnabled(true);
    bridge.setInsertEnabled(false);
    expect(hint.textContent).toBe('Open a TypeScript notebook to insert');
    expect(button(first, 'Insert into notebook').title).toBe(
      'Open a TypeScript notebook to insert',
    );

    // An empty reason is no reason.
    bridge.setInsertEnabled(false, '');
    expect(hint.textContent).toBe('Open a TypeScript notebook to insert');
  });

  it('says so on the Insert button when the app refuses the insert (#1211)', () => {
    vi.useFakeTimers();
    try {
      const host = example('<pre><code class="language-ts">go()\n</code></pre>');
      exampleActions(host, vi.fn());
      window.__ganymedeReference!.setInsertEnabled(true);
      const insert = button(groups(host)[0]!, 'Insert into notebook');

      insert.click();
      window.__ganymedeReference!.insertRefused?.();
      expect(insert.textContent).toBe('Couldn’t insert');

      vi.advanceTimersByTime(COPY_RESET_MS);
      expect(insert.textContent).toBe('Insert into notebook');

      // With no Insert clicked yet there is nothing to mark.
      window.__ganymedeReference!.insertRefused?.();
      expect(insert.textContent).toBe('Insert into notebook');
    } finally {
      vi.useRealTimers();
    }
  });

  it('marks the Insert a refusal names when two are in flight (#1211)', () => {
    vi.useFakeTimers();
    try {
      const host = example(
        '<pre><code class="language-ts">one()\n</code></pre><pre><code class="language-ts">two()\n</code></pre>',
      );
      const post = vi.fn();
      exampleActions(host, post);
      window.__ganymedeReference!.setInsertEnabled(true);
      const [first, second] = groups(host).map(g => button(g, 'Insert into notebook'));

      first!.click();
      second!.click();
      const requestOf = (call: number): number =>
        (post.mock.calls[call]![0] as { request: number }).request;
      expect(requestOf(0)).not.toBe(requestOf(1));

      // The first is refused after the second was clicked: the first says so.
      window.__ganymedeReference!.insertRefused?.(requestOf(0));
      expect(first!.textContent).toBe('Couldn’t insert');
      expect(second!.textContent).toBe('Insert into notebook');

      // A refusal is told once: the same request again marks nothing.
      vi.advanceTimersByTime(COPY_RESET_MS);
      window.__ganymedeReference!.insertRefused?.(requestOf(0));
      expect(first!.textContent).toBe('Insert into notebook');
    } finally {
      vi.useRealTimers();
    }
  });

  it('resets each refused Insert on its own when two are refused (#1375)', () => {
    vi.useFakeTimers();
    try {
      const host = example(
        '<pre><code class="language-ts">one()\n</code></pre><pre><code class="language-ts">two()\n</code></pre>',
      );
      const post = vi.fn();
      exampleActions(host, post);
      window.__ganymedeReference!.setInsertEnabled(true);
      const [first, second] = groups(host).map(g => button(g, 'Insert into notebook'));

      first!.click();
      second!.click();
      const requestOf = (call: number): number =>
        (post.mock.calls[call]![0] as { request: number }).request;

      // Both are refused within one wait: the second refusal must not cancel
      // the first button's reset.
      window.__ganymedeReference!.insertRefused?.(requestOf(0));
      vi.advanceTimersByTime(COPY_RESET_MS / 2);
      window.__ganymedeReference!.insertRefused?.(requestOf(1));
      expect(first!.textContent).toBe('Couldn’t insert');
      expect(second!.textContent).toBe('Couldn’t insert');

      vi.advanceTimersByTime(COPY_RESET_MS / 2);
      expect(first!.textContent).toBe('Insert into notebook');
      expect(second!.textContent).toBe('Couldn’t insert');

      vi.advanceTimersByTime(COPY_RESET_MS / 2);
      expect(second!.textContent).toBe('Insert into notebook');

      // The same button refused again restarts its own wait.
      first!.click();
      first!.click();
      window.__ganymedeReference!.insertRefused?.(requestOf(2));
      vi.advanceTimersByTime(COPY_RESET_MS / 2);
      window.__ganymedeReference!.insertRefused?.(requestOf(3));
      vi.advanceTimersByTime(COPY_RESET_MS / 2);
      expect(first!.textContent).toBe('Couldn’t insert');
      vi.advanceTimersByTime(COPY_RESET_MS / 2);
      expect(first!.textContent).toBe('Insert into notebook');
    } finally {
      vi.useRealTimers();
    }
  });

  it('without an app offers Copy alone, writing the code to the clipboard', async () => {
    const writeText = vi.fn(async () => {});
    Object.defineProperty(navigator, 'clipboard', { configurable: true, value: { writeText } });

    const host = example('<pre><code class="language-ts">x()\n</code></pre>');
    exampleActions(host);

    const group = groups(host)[0]!;
    expect(Array.from(group.querySelectorAll('button'))).toHaveLength(1);
    const copy = button(group, 'Copy');
    copy.click();
    expect(writeText).toHaveBeenCalledWith('x()');
    await expect.poll(() => copy.textContent).toBe('Copied');
  });

  it('says Copy failed when the clipboard refuses or is missing', async () => {
    const host = example('<pre><code>x()\n</code></pre>');
    exampleActions(host);
    const group = groups(host)[0]!;
    const copy = button(group, 'Copy');

    // No clipboard at all, as in an insecure context.
    copy.click();
    expect(copy.textContent).toBe('Copy failed');

    const writeText = vi.fn(async () => {
      throw new Error('denied');
    });
    Object.defineProperty(navigator, 'clipboard', { configurable: true, value: { writeText } });
    copy.click();
    await expect.poll(() => copy.textContent).toBe('Copy failed');
  });

  it('rendered pages get the buttons and post to the app handler', async () => {
    const postMessage = vi.fn();
    const g = globalThis as { webkit?: unknown };
    g.webkit = { messageHandlers: { referenceExample: { postMessage } } };
    try {
      const rendered = await renderReferenceFragment(
        document,
        '# Page\n\n```ts\nconst x: number = 1;\n```\n',
      );
      const host = document.createElement('div');
      host.append(rendered.fragment);
      document.body.append(host);

      const group = groups(host)[0]!;
      button(group, 'Copy').click();
      expect(postMessage).toHaveBeenCalledWith({
        action: 'copy',
        code: 'const x: number = 1;',
        language: 'typescript',
      });

      window.__ganymedeReference!.setInsertEnabled(true);
      button(group, 'Insert into notebook').click();
      expect(postMessage).toHaveBeenLastCalledWith(
        expect.objectContaining({
          action: 'insert',
          code: 'const x: number = 1;',
          language: 'typescript',
        }),
      );
    } finally {
      delete g.webkit;
    }
  });

  it('skips an empty block, which has nothing to copy', () => {
    const host = example('<pre><code class="language-ts">  \n</code></pre>');
    exampleActions(host, vi.fn());
    expect(groups(host)).toHaveLength(0);
  });

  it('a second Copy restarts the Copied wait', () => {
    vi.useFakeTimers();
    try {
      const host = example('<pre><code class="language-ts">x()\n</code></pre>');
      exampleActions(host, vi.fn());
      const copy = button(groups(host)[0]!, 'Copy');

      copy.click();
      vi.advanceTimersByTime(COPY_RESET_MS - 100);
      copy.click();
      vi.advanceTimersByTime(100);
      expect(copy.textContent).toBe('Copied');
      vi.advanceTimersByTime(COPY_RESET_MS - 100);
      expect(copy.textContent).toBe('Copy');
    } finally {
      vi.useRealTimers();
    }
  });

  it('upper-case fence names normalise too', () => {
    const host = example('<pre><code class="language-TS">x()\n</code></pre>');
    const post = vi.fn();
    exampleActions(host, post);
    button(groups(host)[0]!, 'Copy').click();
    expect(post).toHaveBeenCalledWith({ action: 'copy', code: 'x()', language: 'typescript' });
  });

  it('forgets the Insert buttons of a page that was replaced', () => {
    const first = example('<pre><code class="language-ts">a()\n</code></pre>');
    exampleActions(first, vi.fn());
    const stale = button(groups(first)[0]!, 'Insert into notebook');
    first.remove();

    const second = example('<pre><code class="language-ts">b()\n</code></pre>');
    exampleActions(second, vi.fn());
    window.__ganymedeReference!.setInsertEnabled(true);

    // The detached button is pruned, not updated.
    expect(stale.disabled).toBe(true);
    expect(button(groups(second)[0]!, 'Insert into notebook').disabled).toBe(false);
  });

  it('adds nothing more on a second call', () => {
    const host = example('<pre><code class="language-ts">x()\n</code></pre>');
    exampleActions(host, vi.fn());
    exampleActions(host, vi.fn());

    expect(groups(host)).toHaveLength(1);
    expect(host.querySelectorAll('.ref-example')).toHaveLength(1);
    expect(groups(host)[0]!.querySelectorAll('button')).toHaveLength(2);
    expect(host.querySelector('pre')?.textContent).toBe('x()\n');
  });
});
