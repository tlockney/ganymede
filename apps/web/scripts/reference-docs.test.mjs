// Build-time discovery, link rewriting and asset emission for the offline
// cell API reference (scripts/reference-docs.ts, #423).
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterEach, describe, expect, it } from 'vitest';
import {
  IMAGES_DIR,
  loadReferenceDocs,
  referenceDocs,
  relinkReferenceMarkdown,
} from './reference-docs.ts';

const tempDirs = [];

function makeTempRoot() {
  const dir = mkdtempSync(join(tmpdir(), 'ganymede-ref-docs-'));
  tempDirs.push(dir);
  return dir;
}

function writePkgFile(rootDir, pkgName, relPath, content) {
  const full = join(rootDir, 'node_modules', ...pkgName.split('/'), relPath);
  mkdirSync(join(full, '..'), { recursive: true });
  writeFileSync(full, content);
  return full;
}

afterEach(() => {
  while (tempDirs.length > 0) {
    rmSync(tempDirs.pop(), { recursive: true, force: true });
  }
});

describe('reference-docs', () => {
  it('loads the real ganymede-device reference and omits unavailable cdp-kernel pages', () => {
    const loaded = loadReferenceDocs();
    const device = loaded.pages.find(p => p.id === 'device');
    expect(device).toBeDefined();
    expect(device.packageName).toBe('@tlockney/ganymede-device');
    expect(device.markdown).toContain('# `device` reference');
    expect(device.markdown).toContain('#device-info-options');
    // Currently installed cdp-kernel may or may not ship docs/; either way no broken pages appear.
    for (const page of loaded.pages) {
      expect(page.markdown.length).toBeGreaterThan(0);
    }
  });

  it('gracefully omits cdp-kernel pages when the package does not ship docs yet', () => {
    const root = makeTempRoot();
    writePkgFile(
      root,
      '@tlockney/cdp-kernel',
      'package.json',
      JSON.stringify({ name: '@tlockney/cdp-kernel', version: '0.17.0' }),
    );
    writePkgFile(
      root,
      '@tlockney/ganymede-device',
      'package.json',
      JSON.stringify({ name: '@tlockney/ganymede-device', version: '0.1.0' }),
    );
    writePkgFile(
      root,
      '@tlockney/ganymede-device',
      'docs/reference.md',
      '# `device` reference\n\n## `device`\n\n### `device.info(options?)`\n',
    );

    const loaded = loadReferenceDocs({ rootDir: root });
    expect(loaded.pages.map(p => p.id)).toEqual(['device']);
    expect(loaded.pages[0].packageVersion).toBe('0.1.0');
    expect(loaded.images.size).toBe(0);
  });

  it('includes jupyter, widgets, and widget images when cdp-kernel ships them', () => {
    const root = makeTempRoot();
    writePkgFile(
      root,
      '@tlockney/cdp-kernel',
      'package.json',
      JSON.stringify({ name: '@tlockney/cdp-kernel', version: '0.18.0' }),
    );
    writePkgFile(
      root,
      '@tlockney/cdp-kernel',
      'docs/jupyter-reference.md',
      [
        '# `jupyter` reference',
        '',
        '<!-- notebook: public/notebooks/jupyter-reference.ipynb -->',
        '',
        'See [guide](jupyter-api.md#charts) and [widget model](widgets-reference.md#widget-model).',
        'Literal inline code: `[keep](jupyter-api.md)` stays untouched.',
        '',
        '```ts cell',
        '// [keep](widgets-reference.md) inside code fence',
        'await jupyter.display("hi");',
        '```',
      ].join('\n'),
    );
    writePkgFile(
      root,
      '@tlockney/cdp-kernel',
      'docs/widgets-reference.md',
      [
        '---',
        'outline: [2, 4]',
        '---',
        '',
        '# Widgets and comms reference',
        '',
        'See [jupyter](jupyter-reference.md#jupyter-widget-options), [guide](widgets.md), and [site](/docs/other).',
        '',
        '![Counter](images/widgets/counter.png)',
      ].join('\n'),
    );
    const pngBytes = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
    writePkgFile(root, '@tlockney/cdp-kernel', 'docs/images/widgets/counter.png', pngBytes);
    writePkgFile(root, '@tlockney/cdp-kernel', 'docs/images/widgets/.DS_Store', 'ignore me');
    writePkgFile(
      root,
      '@tlockney/ganymede-device',
      'package.json',
      JSON.stringify({ name: '@tlockney/ganymede-device', version: '0.0.0' }),
    );
    writePkgFile(root, '@tlockney/ganymede-device', 'docs/reference.md', '# `device` reference\n');

    const loaded = loadReferenceDocs({ rootDir: root, base: '/app/' });
    expect(loaded.pages.map(p => p.id)).toEqual(['jupyter', 'widgets', 'device']);

    const jupyter = loaded.pages[0];
    expect(jupyter.packageVersion).toBe('0.18.0');
    expect(jupyter.markdown).not.toContain('<!-- notebook:');
    expect(jupyter.markdown).toContain('[guide](https://cdp-kernel.org/docs/jupyter-api#charts)');
    expect(jupyter.markdown).toContain('[widget model](?page=widgets#widget-model)');
    expect(jupyter.markdown).toContain('`[keep](jupyter-api.md)`');
    expect(jupyter.markdown).toContain('```ts\n// [keep](widgets-reference.md) inside code fence');
    expect(jupyter.markdown).not.toContain('```ts cell');

    const widgets = loaded.pages[1];
    expect(widgets.markdown).not.toContain('outline: [2, 4]');
    expect(widgets.markdown).toContain('[jupyter](?page=jupyter#jupyter-widget-options)');
    expect(widgets.markdown).toContain('[guide](https://cdp-kernel.org/docs/widgets)');
    expect(widgets.markdown).toContain('[site](https://cdp-kernel.org/docs/other)');
    expect(widgets.markdown).toContain(`![Counter](/app/${IMAGES_DIR}/widgets/counter.png)`);

    expect([...loaded.images.keys()]).toEqual(['widgets/counter.png']);
  });

  it('falls back to upstream docs URL when a linked sibling reference page is not bundled', () => {
    const out = relinkReferenceMarkdown(
      'See [widgets](widgets-reference.md#widget-model) and [missing](images/widgets/nope.png).',
      {
        repo: 'tlockney/cdp-kernel',
        docsDir: 'docs/',
        site: 'https://cdp-kernel.org/docs/',
      },
      {
        base: '/',
        bundledPages: new Map([['jupyter-reference.md', 'jupyter']]),
        bundledImages: new Set(),
      },
    );
    expect(out).toContain('[widgets](https://cdp-kernel.org/docs/widgets-reference#widget-model)');
    expect(out).toContain(
      '[missing](https://github.com/tlockney/cdp-kernel/blob/main/docs/images/widgets/nope.png)',
    );
  });

  it('emits image assets only when virtual:reference-docs is imported and serves them safely in dev', () => {
    const root = makeTempRoot();
    const pngBytes = Buffer.from([0x89, 0x50, 0x4e, 0x47]);
    writePkgFile(
      root,
      '@tlockney/cdp-kernel',
      'docs/widgets-reference.md',
      '# Widgets\n\n![Counter](images/widgets/counter.png)\n',
    );
    const pngPath = writePkgFile(
      root,
      '@tlockney/cdp-kernel',
      'docs/images/widgets/counter.png',
      pngBytes,
    );

    const plugin = referenceDocs({ rootDir: root });
    plugin.configResolved({ base: '/base/' });

    // Before virtual:reference-docs is loaded (e.g. Quick Look build), nothing is emitted.
    const emitted = [];
    const bundleCtx = { emitFile: f => emitted.push(f) };
    plugin.generateBundle.call(bundleCtx);
    expect(emitted).toEqual([]);

    // After loading the virtual module, watch files are registered and images are emitted.
    const watched = [];
    const resolved = plugin.resolveId('virtual:reference-docs');
    const code = plugin.load.call({ addWatchFile: f => watched.push(f) }, resolved);
    expect(watched).toHaveLength(1);
    const pages = JSON.parse(code.replace(/^export default /, '').replace(/;$/, ''));
    expect(pages).toHaveLength(1);
    expect(pages[0].markdown).toContain(`/base/${IMAGES_DIR}/widgets/counter.png`);

    plugin.generateBundle.call(bundleCtx);
    expect(emitted).toHaveLength(1);
    expect(emitted[0].fileName).toBe(`${IMAGES_DIR}/widgets/counter.png`);
    expect(Buffer.compare(emitted[0].source, readFileSync(pngPath))).toBe(0);

    // Dev server middleware serves known images and rejects traversal / malformed paths.
    let middleware;
    plugin.configureServer({
      middlewares: {
        use: fn => {
          middleware = fn;
        },
      },
    });

    const invoke = url => {
      const headers = {};
      let body;
      let calledNext = false;
      middleware(
        { url },
        {
          setHeader: (k, v) => {
            headers[k] = v;
          },
          end: data => {
            body = data;
          },
        },
        () => {
          calledNext = true;
        },
      );
      return { headers, body, calledNext };
    };

    const ok = invoke(`/base/${IMAGES_DIR}/widgets/counter.png?v=1`);
    expect(ok.calledNext).toBe(false);
    expect(ok.headers['Content-Type']).toBe('image/png');
    expect(ok.headers['X-Content-Type-Options']).toBe('nosniff');
    expect(Buffer.compare(ok.body, pngBytes)).toBe(0);

    expect(invoke(`/base/${IMAGES_DIR}/../package.json`).calledNext).toBe(true);
    expect(invoke(`/base/${IMAGES_DIR}/%E0%A4%A`).calledNext).toBe(true);
    expect(invoke('/other/path.png').calledNext).toBe(true);
  });

  it('preserves empty and dot-relative bases and serves bundled PNG/SVG images in dev', () => {
    const root = makeTempRoot();
    const svgText = '<svg xmlns="http://www.w3.org/2000/svg"></svg>';
    writePkgFile(
      root,
      '@tlockney/cdp-kernel',
      'docs/widgets-reference.md',
      '# Widgets\n\n![Diagram](images/widgets/diagram.svg)\n',
    );
    writePkgFile(root, '@tlockney/cdp-kernel', 'docs/images/widgets/diagram.svg', svgText);

    const emptyBase = loadReferenceDocs({ rootDir: root, base: '' });
    expect(emptyBase.pages[0].markdown).toContain(`![Diagram](${IMAGES_DIR}/widgets/diagram.svg)`);
    expect(emptyBase.pages[0].markdown).not.toContain(`/${IMAGES_DIR}/widgets/diagram.svg`);

    const dotBase = loadReferenceDocs({ rootDir: root, base: './' });
    expect(dotBase.pages[0].markdown).toContain(`![Diagram](./${IMAGES_DIR}/widgets/diagram.svg)`);

    for (const relBase of ['', './']) {
      const plugin = referenceDocs({ rootDir: root });
      plugin.configResolved({ base: relBase });
      let middleware;
      plugin.configureServer({
        middlewares: {
          use: fn => {
            middleware = fn;
          },
        },
      });
      const headers = {};
      let body;
      let calledNext = false;
      middleware(
        { url: `/${IMAGES_DIR}/widgets/diagram.svg` },
        {
          setHeader: (k, v) => {
            headers[k] = v;
          },
          end: data => {
            body = data;
          },
        },
        () => {
          calledNext = true;
        },
      );
      expect(calledNext).toBe(false);
      expect(headers['Content-Type']).toBe('image/svg+xml');
      expect(headers['X-Content-Type-Options']).toBe('nosniff');
      expect(body.toString('utf8')).toBe(svgText);
    }
  });

  it('ships docs/reference.md in packages/device/package.json files and exports', () => {
    const pkg = JSON.parse(
      readFileSync(join(process.cwd(), 'packages/device/package.json'), 'utf8'),
    );
    expect(pkg.files).toContain('docs/reference.md');
    expect(pkg.exports['./docs/reference.md']).toBe('./docs/reference.md');
    const docText = readFileSync(join(process.cwd(), 'packages/device/docs/reference.md'), 'utf8');
    expect(docText).toContain('# `device` reference');
  });
});
