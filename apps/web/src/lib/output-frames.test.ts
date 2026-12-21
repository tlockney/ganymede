import '../test/notebook-env';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { Contents } from '@jupyterlab/services';
import { MimeModel } from '@jupyterlab/rendermime';
import type { IRenderMime } from '@jupyterlab/rendermime-interfaces';
import { Widget } from '@lumino/widgets';

// The renderers the app swaps into JupyterLab's registry, rendered for
// real in jsdom. jsdom doesn't run a frame's srcdoc, so what the frame
// does once loaded is left to the end-to-end suite.

const { createRendermime } = await import('./jupyterlab');
const {
  FRAME_CSP,
  MAX_HEIGHT,
  SanitizedMarkdown,
  forgetFrame,
  frameDocument,
  javascriptBody,
  renderFrame,
  withTextColor,
} = await import('./output-frames');

const contents = {
  getDownloadUrl: async (path: string) => `/files/${path}`,
} as unknown as Contents.IManager;
const rendermime = createRendermime('Io.ipynb', contents);
const renderers: IRenderMime.IRenderer[] = [];

async function render(mimeType: string, source: string, trusted: boolean) {
  const renderer = rendermime.createRenderer(mimeType);
  renderers.push(renderer);
  document.body.appendChild(renderer.node);
  await renderer.renderModel(new MimeModel({ data: { [mimeType]: source }, trusted }));
  return renderer.node;
}

afterEach(() => {
  for (const r of renderers.splice(0)) {
    r.node.remove();
    r.dispose();
  }
  delete (window as { pwned?: boolean }).pwned;
});

describe('output frames', () => {
  it('renders trusted HTML in a sandboxed frame without the same origin', async () => {
    const node = await render('text/html', '<b>Io</b><script>window.pwned = true</script>', true);
    const frame = node.querySelector('iframe')!;
    const sandbox = frame.getAttribute('sandbox')!.split(' ');
    expect(sandbox).toContain('allow-scripts');
    expect(sandbox).not.toContain('allow-same-origin');
    expect(frame.srcdoc).toContain(`content="${FRAME_CSP}"`);
    expect(frame.srcdoc).toContain('<b>Io</b>');
    expect(node.querySelector('b')).toBeNull();
    expect((window as { pwned?: boolean }).pwned).toBeUndefined();
  });

  it('sanitizes untrusted HTML in the page, as JupyterLab does', async () => {
    const node = await render('text/html', '<b>Io</b><img src=x onerror="pwned=1">', false);
    expect(node.querySelector('iframe')).toBeNull();
    expect(node.querySelector('b')).toHaveTextContent('Io');
    expect(node.querySelector('img')?.getAttribute('onerror')).toBeNull();
  });

  it('runs trusted JavaScript in a frame, never in the page', async () => {
    const node = await render('application/javascript', 'window.pwned = true', true);
    expect(node.querySelector('iframe')!.srcdoc).toContain(javascriptBody('window.pwned = true'));
    expect((window as { pwned?: boolean }).pwned).toBeUndefined();
  });

  it('runs untrusted JavaScript in a frame only after Run', async () => {
    const node = await render('application/javascript', 'window.pwned = true', false);
    expect(node.querySelector('iframe')).toBeNull();
    node.querySelector('button')!.click();
    expect(node.querySelector('iframe')).not.toBeNull();
    expect((window as { pwned?: boolean }).pwned).toBeUndefined();
  });

  it("keeps a script's closing tag in JavaScript from ending the frame's script", () => {
    const body = javascriptBody('const s = "</script><b>x</b>";');
    expect(body.match(/<\/script>/g)).toHaveLength(1);
    expect(body).toContain('\\u003c/script>');
  });

  it('shows untrusted SVG as an image, where its scripts do not run', async () => {
    const svg =
      '<svg xmlns="http://www.w3.org/2000/svg"><circle r="4"/><script>window.pwned = true</script></svg>';
    const node = await render('image/svg+xml', svg, false);
    expect(node.querySelector('svg')).toBeNull();
    expect(node.querySelector('img')!.src).toBe(`data:image/svg+xml,${encodeURIComponent(svg)}`);
    expect((window as { pwned?: boolean }).pwned).toBeUndefined();
    // Chosen over the plain-text repr, as a trusted one is.
    expect(
      rendermime.preferredMimeType({ 'image/svg+xml': svg, 'text/plain': '<Figure>' }, 'ensure'),
    ).toBe('image/svg+xml');
  });

  it("gives an SVG image's currentColor the theme's text color (#366)", async () => {
    document.body.style.setProperty('--jp-content-font-color1', 'rgba(255, 255, 255, 1)');
    try {
      const svg =
        '<svg xmlns="http://www.w3.org/2000/svg" fill="currentColor"><text>Year</text></svg>';
      const node = await render('image/svg+xml', svg, true);
      const src = decodeURIComponent(node.querySelector('img')!.src.split(',')[1]!);
      expect(src).toContain('color="rgba(255, 255, 255, 1)"');
      expect(src).toContain('<text>Year</text>');

      // Recolored when the theme changes, still one image.
      document.body.style.setProperty('--jp-content-font-color1', 'rgba(0, 0, 0, 1)');
      document.body.dataset.jpThemeLight = 'true';
      await new Promise(resolve => setTimeout(resolve, 0));
      const imgs = node.querySelectorAll('img');
      expect(imgs).toHaveLength(1);
      expect(decodeURIComponent(imgs[0]!.src.split(',')[1]!)).toContain('color="rgba(0, 0, 0, 1)"');

      // Also recolors when switching between two themes of the same light/dark polarity (#856).
      document.body.style.setProperty('--jp-content-font-color1', '#073642');
      document.documentElement.dataset.theme = 'solarized';
      await new Promise(resolve => setTimeout(resolve, 0));
      expect(decodeURIComponent(node.querySelector('img')!.src.split(',')[1]!)).toContain(
        'color="#073642"',
      );
    } finally {
      document.body.style.removeProperty('--jp-content-font-color1');
      delete document.body.dataset.jpThemeLight;
      delete document.documentElement.dataset.theme;
      delete document.documentElement.dataset.scheme;
    }
  });

  it('prefers the active theme --text over JupyterLab body defaults even when rendering detached (#856)', async () => {
    document.body.style.setProperty('--jp-content-font-color1', '#000000de');
    document.documentElement.style.setProperty('--text', '#1d1d1f');
    const renderer = rendermime.createRenderer('image/svg+xml');
    renderers.push(renderer);
    try {
      // Rendered BEFORE attaching to the DOM, just as JupyterLab OutputArea does.
      await renderer.renderModel(
        new MimeModel({
          data: {
            'image/svg+xml':
              '<svg xmlns="http://www.w3.org/2000/svg" fill="currentColor"><text>Axes</text></svg>',
          },
          trusted: true,
        }),
      );
      expect(decodeURIComponent(renderer.node.querySelector('img')!.src)).toContain(
        'color="#1d1d1f"',
      );
      expect(frameDocument('<p>Hi</p>', undefined, renderer.node)).toContain('color:#1d1d1f;');

      document.body.appendChild(renderer.node);
      document.documentElement.style.setProperty('--text', '#eceff4');
      document.documentElement.dataset.theme = 'nord';
      await new Promise(resolve => setTimeout(resolve, 0));
      expect(decodeURIComponent(renderer.node.querySelector('img')!.src)).toContain(
        'color="#eceff4"',
      );
    } finally {
      document.body.style.removeProperty('--jp-content-font-color1');
      document.documentElement.style.removeProperty('--text');
      delete document.documentElement.dataset.theme;
    }
  });

  it('uses the forced document color scheme in frameDocument (#856)', () => {
    document.documentElement.dataset.scheme = 'dark';
    try {
      expect(frameDocument('<p>Hi</p>')).toContain('<meta name="color-scheme" content="dark">');
      document.documentElement.dataset.scheme = 'light';
      expect(frameDocument('<p>Hi</p>')).toContain('<meta name="color-scheme" content="light">');
    } finally {
      delete document.documentElement.dataset.scheme;
    }
  });

  it("keeps an SVG's own color, and source that doesn't parse", () => {
    const own = '<svg xmlns="http://www.w3.org/2000/svg" color="red"><circle r="4"/></svg>';
    expect(withTextColor(own, 'white')).toBe(own);
    expect(withTextColor('<svg><circle r="4"></svg>', 'white')).not.toContain('color=');
    // A root without the namespace, as some kernels send.
    const bare = withTextColor('<svg width="10"><circle r="4"/></svg>', 'white');
    expect(bare).toContain('color="white"');
    expect(bare).toContain('xmlns="http://www.w3.org/2000/svg"');
    expect(withTextColor(own, '')).toBe(own);
  });

  it('sanitizes Markdown outputs even when trusted', async () => {
    const node = await render('text/markdown', 'Io <img src=x onerror="pwned=1">', true);
    expect(node.querySelector('img')?.getAttribute('onerror')).toBeNull();
  });

  it('keeps currency dollars out of MathJax across lists and same-line pairs while typesetting real math', async () => {
    const typesetCalls: string[] = [];
    const fakeTypesetter: IRenderMime.ILatexTypesetter = {
      typeset: async (el: HTMLElement) => {
        typesetCalls.push(el.textContent ?? '');
        const mjx = document.createElement('mjx-container');
        mjx.textContent = el.textContent ?? '';
        el.replaceChildren(mjx);
      },
    };
    const localRendermime = rendermime.clone({ latexTypesetter: fakeTypesetter });
    const host = document.createElement('div');
    document.body.appendChild(host);
    const renderer = localRendermime.createRenderer('text/markdown');
    renderers.push(renderer);
    try {
      Widget.attach(renderer, host);
      const summary = [
        '## Summary (data pulled 2026-11-17)',
        '',
        '1. **Funnel:** 293 customers billing $16.11M a year.',
        '2. **Most fixes are mechanical.** 1,418 conflicts.',
        '3. **Full cleanup:** 1,089 Salesforce edits.',
        '4. **Billing is concentrated.** Top 25 hold 63%.',
        '5. **Deals:** 22 open opportunities ($182,747) at 13 customers.',
        '6. **Rankings:** urgency ignores deal size ($0 and $78,990 both get 35), Inspire ($1.20M) is #32.',
        '7. **Pilot:** Roots, Bridge, The Foundry.',
        '8. **Verified:** matches Python.',
      ].join('\n');

      await renderer.renderModel(
        new MimeModel({ data: { 'text/markdown': summary }, trusted: true }),
      );
      expect(typesetCalls).toEqual([]);
      expect(renderer.node.querySelectorAll('ol > li')).toHaveLength(8);
      expect(renderer.node.textContent).toContain('$16.11M');
      expect(renderer.node.textContent).toContain('$182,747');
      expect(renderer.node.textContent).toContain('($0 and $78,990 both get 35)');
      expect(renderer.node.textContent).toContain('($1.20M)');

      // Escaped dollars also stay untouched by MathJax after marked unescapes `\$` -> `$`.
      await renderer.renderModel(
        new MimeModel({ data: { 'text/markdown': 'Deals: \\$0 and \\$78,990.' }, trusted: true }),
      );
      expect(typesetCalls).toEqual([]);
      expect(renderer.node.textContent).toContain('Deals: $0 and $78,990.');

      // Mixed currency + real math typesets ONLY the math spans, never the surrounding `$10`/`$20`.
      await renderer.renderModel(
        new MimeModel({
          data: {
            'text/markdown': '## Cost $E=mc^2$\n\nPrice $10 when $x < y$, or $20 with $$a^2$$.',
          },
          trusted: true,
        }),
      );
      expect(typesetCalls).toEqual(['$E=mc^2$', '$x < y$', '$$a^2$$']);
      expect(renderer.node.querySelectorAll('mjx-container')).toHaveLength(3);
      const heading = renderer.node.querySelector('h2');
      expect(heading?.getAttribute('data-jupyter-id')).toBe('Cost-$E=mc^2$');
      const headerAnchor = heading?.querySelector<HTMLAnchorElement>('a.jp-InternalAnchorLink');
      expect(headerAnchor).not.toBeNull();
      expect(headerAnchor?.getAttribute('href')).toBe('#Cost-$E=mc^2$');
      expect(headerAnchor?.target).toBe('_self');
      expect(renderer.node.textContent).toContain('Price $10');
      expect(renderer.node.textContent).toContain('or $20');
    } finally {
      if (renderer.isAttached) Widget.detach(renderer);
      host.remove();
    }
  });

  it('typesets detached Markdown math on attach without scanning literal currency dollars', async () => {
    const typesetCalls: string[] = [];
    const fakeTypesetter: IRenderMime.ILatexTypesetter = {
      typeset: async (el: HTMLElement) => {
        typesetCalls.push(el.textContent ?? '');
        const mjx = document.createElement('mjx-container');
        mjx.textContent = el.textContent ?? '';
        el.replaceChildren(mjx);
      },
    };
    const localRendermime = rendermime.clone({ latexTypesetter: fakeTypesetter });
    const host = document.createElement('div');
    document.body.appendChild(host);
    const renderer = localRendermime.createRenderer('text/markdown');
    renderers.push(renderer);
    try {
      await renderer.renderModel(
        new MimeModel({
          data: { 'text/markdown': 'Between $10 and $20, $x^2$ grows.' },
          trusted: true,
        }),
      );
      // Not attached yet, so typesetter has not been invoked.
      expect(typesetCalls).toEqual([]);

      Widget.attach(renderer, host);
      await vi.waitFor(() => {
        expect(typesetCalls).toEqual(['$x^2$']);
      });
      expect(renderer.node.querySelectorAll('mjx-container')).toHaveLength(1);
      expect(renderer.node.textContent).toContain('Between $10 and $20');
    } finally {
      if (renderer.isAttached) Widget.detach(renderer);
      host.remove();
    }
  });

  it('renders currency dollars cleanly with the real MathJaxTypesetter', async () => {
    const host = document.createElement('div');
    document.body.appendChild(host);
    const renderer = rendermime.createRenderer('text/markdown');
    renderers.push(renderer);
    try {
      Widget.attach(renderer, host);
      const finding = [
        '**Finding.** Two rankings.',
        "- **A's flaw:** bills $1,688 a year.",
        "- **B's flaw:** $0 or $78,990. Inspire ($1.20M) sits at #32. Formula $x + 1$.",
      ].join('\n');
      await renderer.renderModel(
        new MimeModel({ data: { 'text/markdown': finding }, trusted: true }),
      );
      expect(renderer.node.querySelectorAll('ul > li')).toHaveLength(2);
      expect(renderer.node.querySelectorAll('mjx-container')).toHaveLength(1);
      expect(renderer.node.textContent).toContain('$1,688');
      expect(renderer.node.textContent).toContain('$0 or $78,990');
      expect(renderer.node.textContent).toContain('($1.20M)');

      // Also verify `\\(...\\)`, `\\[...\\]`, and `\begin{equation}` with real MathJax.
      const latexForms = [
        'Inline \\\\(a + b\\\\) and display:',
        '',
        '\\\\[c^2 = a^2 + b^2\\\\]',
        '',
        '\\begin{equation}',
        'E = mc^2',
        '\\end{equation}',
      ].join('\n');
      await renderer.renderModel(
        new MimeModel({ data: { 'text/markdown': latexForms }, trusted: true }),
      );
      expect(renderer.node.querySelectorAll('mjx-container')).toHaveLength(3);
      expect(renderer.node.querySelectorAll("mjx-container[display='true']")).toHaveLength(2);
    } finally {
      if (renderer.isAttached) Widget.detach(renderer);
      host.remove();
    }
  });

  it('drops stale in-flight Markdown renders when a newer render supersedes them', async () => {
    let releaseFirst!: () => void;
    const firstGate = new Promise<void>(resolve => {
      releaseFirst = resolve;
    });
    const typesetCalls: string[] = [];
    const slowTypesetter: IRenderMime.ILatexTypesetter = {
      typeset: async (el: HTMLElement) => {
        typesetCalls.push(el.textContent ?? '');
        if (el.textContent === '$a$') await firstGate;
        const mjx = document.createElement('mjx-container');
        mjx.textContent = el.textContent ?? '';
        el.replaceChildren(mjx);
      },
    };
    const localRendermime = rendermime.clone({ latexTypesetter: slowTypesetter });
    const host = document.createElement('div');
    document.body.appendChild(host);
    const renderer = localRendermime.createRenderer('text/markdown');
    renderers.push(renderer);
    try {
      Widget.attach(renderer, host);
      const first = renderer.renderModel(
        new MimeModel({ data: { 'text/markdown': 'First $a$ and $b$' }, trusted: true }),
      );
      await vi.waitFor(() => {
        expect(typesetCalls).toEqual(['$a$']);
      });
      const second = renderer.renderModel(
        new MimeModel({ data: { 'text/markdown': 'Second $c$' }, trusted: true }),
      );
      await second;
      releaseFirst();
      await first;

      // `$b$` from the superseded render must never be typeset.
      expect(typesetCalls).toEqual(['$a$', '$c$']);
      expect(renderer.node.textContent).toContain('Second');
      expect(renderer.node.textContent).not.toContain('First');
    } finally {
      if (renderer.isAttached) Widget.detach(renderer);
      host.remove();
    }
  });

  describe('SanitizedMarkdown._typesetPending render guards (#1104)', () => {
    type Gate = { promise: Promise<void>; open: () => void };
    const gate = (): Gate => {
      let open!: () => void;
      const promise = new Promise<void>(resolve => {
        open = resolve;
      });
      return { promise, open };
    };

    /** A renderer whose parser holds back any source containing `Slow` until its gate opens. */
    function gatedRenderer(typesetter: IRenderMime.ILatexTypesetter) {
      const parseGates = new Map<string, Gate>();
      const parser: IRenderMime.IMarkdownParser = {
        render: async (src: string) => {
          const slow = /Slow\d/.exec(src)?.[0];
          if (slow) {
            const g = gate();
            parseGates.set(slow, g);
            await g.promise;
          }
          return `<p>${src}</p>`;
        },
      };
      const renderer = rendermime
        .clone({ markdownParser: parser, latexTypesetter: typesetter })
        .createRenderer('text/markdown');
      renderers.push(renderer);
      const host = document.createElement('div');
      document.body.appendChild(host);
      const model = (md: string) => new MimeModel({ data: { 'text/markdown': md }, trusted: true });
      return { renderer, host, parseGates, model };
    }

    const settle = () => new Promise(resolve => setTimeout(resolve, 0));

    it('ignores a stale onAfterAttach callback that runs after a newer render set its math but before it typesets', async () => {
      const calls: string[] = [];
      const { renderer, host, parseGates, model } = gatedRenderer({
        typeset: async (el: HTMLElement) => {
          calls.push(el.textContent ?? '');
          await Promise.resolve();
        },
      });
      try {
        // Render 1 is held in its parser; attaching queues a callback holding seq 1.
        const first = renderer.renderModel(model('Slow1 $a$'));
        await vi.waitFor(() => expect(parseGates.has('Slow1')).toBe(true));
        // `_lastRender` settles when render 1 does. Hooking it before the attach below puts
        // this re-attach ahead of the stale callback, so render 2's own callback (queued by
        // the re-attach) runs behind it: the stale seq-1 callback sees render 2's math pending
        // and the widget attached, and only its `seq` guard stands in the way.
        const lastRender = (renderer as unknown as { _lastRender: Promise<void> })._lastRender;
        void lastRender.then(() => Widget.attach(renderer, host));
        Widget.attach(renderer, host);
        Widget.detach(renderer);
        // Render 2 finishes while detached: `_pendingMath` holds both of its nodes, untypeset.
        await renderer.renderModel(model('Fresh2 $b$ and $c$'));
        expect(calls).toEqual([]);
        parseGates.get('Slow1')!.open();
        await first;
        await vi.waitFor(() => expect(calls).toEqual(['$b$', '$c$']));
        await settle();
        expect(calls).toEqual(['$b$', '$c$']);
        expect(renderer.node.querySelectorAll('.gn-math')).toHaveLength(2);
      } finally {
        if (renderer.isAttached) Widget.detach(renderer);
        host.remove();
      }
    });

    it('stops typesetting superseded math even while its nodes are still connected', async () => {
      const calls: string[] = [];
      const typesetGate = gate();
      const { renderer, host, parseGates, model } = gatedRenderer({
        typeset: async (el: HTMLElement) => {
          calls.push(el.textContent ?? '');
          if (el.textContent === '$a$') await typesetGate.promise;
        },
      });
      try {
        Widget.attach(renderer, host);
        const first = renderer.renderModel(model('Fresh1 $a$ and $b$'));
        await vi.waitFor(() => expect(calls).toEqual(['$a$']));
        const [nodeA, nodeB] = Array.from(renderer.node.querySelectorAll<HTMLElement>('.gn-math'));
        // Render 2's parser is held, so render 1's DOM is not replaced: its nodes stay connected.
        const second = renderer.renderModel(model('Slow2 $c$'));
        await vi.waitFor(() => expect(parseGates.has('Slow2')).toBe(true));
        expect(nodeA!.isConnected && nodeB!.isConnected).toBe(true);
        typesetGate.open();
        await first;
        await settle();
        // Only the `seq` guard (not `isConnected`) can keep render 1 from typesetting `$b$`.
        expect(calls).toEqual(['$a$']);
        parseGates.get('Slow2')!.open();
        await second;
        await vi.waitFor(() => expect(calls).toEqual(['$a$', '$c$']));
      } finally {
        if (renderer.isAttached) Widget.detach(renderer);
        host.remove();
      }
    });
  });

  it('resumes remaining math nodes after mid-typeset detach/reattach and keeps indented code literal', async () => {
    let releaseFirst!: () => void;
    const firstGate = new Promise<void>(resolve => {
      releaseFirst = resolve;
    });
    const typesetCalls: string[] = [];
    const slowTypesetter: IRenderMime.ILatexTypesetter = {
      typeset: async (el: HTMLElement) => {
        typesetCalls.push(el.textContent ?? '');
        if (el.textContent === '$a$') await firstGate;
        const mjx = document.createElement('mjx-container');
        mjx.textContent = el.textContent ?? '';
        el.replaceChildren(mjx);
      },
    };
    const localRendermime = rendermime.clone({ latexTypesetter: slowTypesetter });
    const host = document.createElement('div');
    document.body.appendChild(host);
    const renderer = localRendermime.createRenderer('text/markdown');
    renderers.push(renderer);
    try {
      Widget.attach(renderer, host);
      const rendering = renderer.renderModel(
        new MimeModel({
          data: { 'text/markdown': 'Math $a$ and $b$.\n\n    const indented = "$c$";' },
          trusted: true,
        }),
      );
      await vi.waitFor(() => {
        expect(typesetCalls).toEqual(['$a$']);
      });
      // Detach mid-typeset before `$b$` runs, then let `$a$` finish.
      Widget.detach(renderer);
      releaseFirst();
      await rendering;
      expect(typesetCalls).toEqual(['$a$']);

      // Re-attaching resumes with `$b$` without re-typesetting `$a$`, and indented `$c$` stays code.
      Widget.attach(renderer, host);
      await vi.waitFor(() => {
        expect(typesetCalls).toEqual(['$a$', '$b$']);
      });
      expect(renderer.node.querySelector('pre code')?.textContent).toContain(
        'const indented = "$c$";',
      );
    } finally {
      if (renderer.isAttached) Widget.detach(renderer);
      host.remove();
    }
  });

  it('guards stale parses, stale URL resolution, onAfterAttach races, anchor hardening, allowNamedProperties, and null parser', async () => {
    // 1. Stale render superseded during `markdownParser.render` must not overwrite newer render.
    let releaseParse1!: (html: string) => void;
    const parser: IRenderMime.IMarkdownParser = {
      render: (src: string) =>
        src.includes('Slow1')
          ? new Promise<string>(resolve => {
              releaseParse1 = resolve;
            })
          : Promise.resolve(`<p>${src}</p>`),
    };
    const parseHost = document.createElement('div');
    document.body.appendChild(parseHost);
    const parseRenderer = rendermime
      .clone({ markdownParser: parser })
      .createRenderer('text/markdown');
    renderers.push(parseRenderer);
    try {
      Widget.attach(parseRenderer, parseHost);
      const r1 = parseRenderer.renderModel(
        new MimeModel({ data: { 'text/markdown': 'Slow1' }, trusted: true }),
      );
      const r2 = parseRenderer.renderModel(
        new MimeModel({ data: { 'text/markdown': 'Fast2' }, trusted: true }),
      );
      await r2;
      releaseParse1('<p>Stale1</p>');
      await r1;
      expect(parseRenderer.node.textContent).toBe('Fast2');
    } finally {
      if (parseRenderer.isAttached) Widget.detach(parseRenderer);
      parseHost.remove();
    }

    // 2. Stale render superseded during `renderHTML` URL resolution + `onAfterAttach` detach guard.
    let releaseResolve1: ((url: string) => void) | undefined;
    const slowResolver: IRenderMime.IResolver = {
      resolveUrl: (url: string) =>
        url === 'slow.png'
          ? new Promise<string>(resolve => {
              releaseResolve1 = resolve;
            })
          : Promise.resolve(url),
      getDownloadUrl: async (url: string) => `/files/${url}`,
      isLocal: (url: string) => !url.startsWith('http'),
    };
    const typesetCalls: string[] = [];
    const anchorTypesetter: IRenderMime.ILatexTypesetter = {
      typeset: async (el: HTMLElement) => {
        typesetCalls.push(el.textContent ?? '');
        const a = document.createElement('a');
        a.href = 'https://example.com';
        a.textContent = el.textContent ?? '';
        el.replaceChildren(a);
      },
    };
    const resolveHost = document.createElement('div');
    document.body.appendChild(resolveHost);
    const resolveRenderer = rendermime
      .clone({ resolver: slowResolver, latexTypesetter: anchorTypesetter })
      .createRenderer('text/markdown');
    renderers.push(resolveRenderer);
    try {
      // Wait until render 1 actually enters `renderHTML`'s async `resolveUrl` before superseding.
      const detachedRender = resolveRenderer.renderModel(
        new MimeModel({
          data: { 'text/markdown': '![alt](slow.png) $stale$' },
          trusted: true,
        }),
      );
      await vi.waitFor(() => {
        expect(releaseResolve1).toBeTypeOf('function');
      });
      // Attach and immediately detach so `onAfterAttach`'s queued callback sees `!isAttached`.
      Widget.attach(resolveRenderer, resolveHost);
      Widget.detach(resolveRenderer);
      // Supersede with a fast attached render that also tests `hardenAnchorLinks` on typeset math anchors,
      // reference link URL preservation with `$`, and (via heading) that stale render 1 does not run
      // post-`renderHTML` hydration/header-anchoring on top of render 2.
      Widget.attach(resolveRenderer, resolveHost);
      await resolveRenderer.renderModel(
        new MimeModel({
          data: { 'text/markdown': '## Fresh $fresh$ and [ref][1]\n\n[1]: ./dir/$a/$b.md' },
          trusted: true,
        }),
      );
      releaseResolve1!('slow.png');
      await detachedRender;
      // Flush microtasks for any queued `onAfterAttach` callbacks.
      await new Promise(resolve => setTimeout(resolve, 0));

      expect(typesetCalls).toEqual(['$fresh$']);
      expect(resolveRenderer.node.querySelectorAll('a.jp-InternalAnchorLink')).toHaveLength(1);
      const mathAnchor = resolveRenderer.node.querySelector<HTMLAnchorElement>('.gn-math a');
      expect(mathAnchor?.target).toBe('_blank');
      expect(mathAnchor?.rel).toBe('noopener');
      const refAnchor = resolveRenderer.node.querySelector<HTMLAnchorElement>('a[href*="$a/$b"]');
      expect(refAnchor?.getAttribute('href')).toContain('/files/./dir/$a/$b.md');
    } finally {
      if (resolveRenderer.isAttached) Widget.detach(resolveRenderer);
      resolveHost.remove();
    }

    // 2b. `!isAttached` guard when node is DOM-connected without `Widget.attach`, and
    // pre-splice `seq !== _renderSeq` guard when stale `onAfterAttach` fires while attached.
    let releaseRaceParse!: (html: string) => void;
    const raceParser: IRenderMime.IMarkdownParser = {
      render: (src: string) =>
        src.includes('Race1')
          ? new Promise<string>(resolve => {
              releaseRaceParse = resolve;
            })
          : Promise.resolve(`<p>${src}</p>`),
    };
    const raceCalls: string[] = [];
    const raceTypesetter: IRenderMime.ILatexTypesetter = {
      typeset: async (el: HTMLElement) => {
        raceCalls.push(el.textContent ?? '');
        const mjx = document.createElement('mjx-container');
        mjx.textContent = el.textContent ?? '';
        el.replaceChildren(mjx);
      },
    };
    const raceHost = document.createElement('div');
    document.body.appendChild(raceHost);
    const raceRenderer = rendermime
      .clone({ markdownParser: raceParser, latexTypesetter: raceTypesetter })
      .createRenderer('text/markdown');
    renderers.push(raceRenderer);
    try {
      // `!isAttached` check must block typesetting even if the DOM node is connected directly.
      await raceRenderer.renderModel(
        new MimeModel({ data: { 'text/markdown': 'Detached $x$' }, trusted: true }),
      );
      Widget.attach(raceRenderer, raceHost);
      Widget.detach(raceRenderer);
      raceHost.appendChild(raceRenderer.node);
      await new Promise(resolve => setTimeout(resolve, 0));
      expect(raceCalls).toEqual([]);
      raceRenderer.node.remove();

      // Stale `onAfterAttach` (seq=1) firing while re-attached must not splice seq=2's `_pendingMath`.
      const slow1 = raceRenderer.renderModel(
        new MimeModel({ data: { 'text/markdown': 'Race1 $a$' }, trusted: true }),
      );
      Widget.attach(raceRenderer, raceHost);
      Widget.detach(raceRenderer);
      await raceRenderer.renderModel(
        new MimeModel({ data: { 'text/markdown': 'Race2 $b$' }, trusted: true }),
      );
      releaseRaceParse('<p>Stale1</p>');
      Widget.attach(raceRenderer, raceHost);
      await slow1;
      await vi.waitFor(() => {
        expect(raceCalls).toEqual(['$b$']);
      });
    } finally {
      if (raceRenderer.isAttached) Widget.detach(raceRenderer);
      raceHost.remove();
    }

    // 2c. `isDisposed` guards mid-parse, mid-`renderHTML`, and mid-`typeset`.
    let releaseDisposedParse!: (html: string) => void;
    const disposedParseRenderer = rendermime
      .clone({
        markdownParser: {
          render: () =>
            new Promise<string>(resolve => {
              releaseDisposedParse = resolve;
            }),
        },
      })
      .createRenderer('text/markdown');
    renderers.push(disposedParseRenderer);
    const dp = disposedParseRenderer.renderModel(
      new MimeModel({ data: { 'text/markdown': 'Disposed parse' }, trusted: true }),
    );
    disposedParseRenderer.dispose();
    releaseDisposedParse('<p>ShouldNotAppear</p>');
    await dp;
    expect(disposedParseRenderer.node.textContent).toBe('');

    let releaseDisposedResolve: ((url: string) => void) | undefined;
    const disposedResolveRenderer = rendermime
      .clone({
        resolver: {
          resolveUrl: () =>
            new Promise<string>(resolve => {
              releaseDisposedResolve = resolve;
            }),
          getDownloadUrl: async (url: string) => `/files/${url}`,
          isLocal: () => true,
        },
      })
      .createRenderer('text/markdown');
    renderers.push(disposedResolveRenderer);
    const dr = disposedResolveRenderer.renderModel(
      new MimeModel({ data: { 'text/markdown': '## Disposed $x$ ![i](a.png)' }, trusted: true }),
    );
    await vi.waitFor(() => {
      expect(releaseDisposedResolve).toBeTypeOf('function');
    });
    disposedResolveRenderer.dispose();
    releaseDisposedResolve!('a.png');
    await dr;
    expect(disposedResolveRenderer.node.querySelector('.gn-math')).toBeNull();
    expect(disposedResolveRenderer.node.querySelector('a.jp-InternalAnchorLink')).toBeNull();

    let releaseDisposedTypeset!: () => void;
    const disposedTypesetCalls: string[] = [];
    let mathLinkEl: HTMLAnchorElement | null = null;
    const disposedTypesetHost = document.createElement('div');
    document.body.appendChild(disposedTypesetHost);
    const disposedTypesetRenderer = rendermime
      .clone({
        resolver: slowResolver,
        latexTypesetter: {
          typeset: async (el: HTMLElement) => {
            disposedTypesetCalls.push(el.textContent ?? '');
            const a = document.createElement('a');
            a.href = 'https://example.com';
            a.textContent = el.textContent ?? '';
            el.replaceChildren(a);
            if (el.textContent === '$a$') {
              mathLinkEl = a;
              await new Promise<void>(resolve => {
                releaseDisposedTypeset = resolve;
              });
            }
          },
        },
      })
      .createRenderer('text/markdown');
    renderers.push(disposedTypesetRenderer);
    try {
      Widget.attach(disposedTypesetRenderer, disposedTypesetHost);
      const dt = disposedTypesetRenderer.renderModel(
        new MimeModel({ data: { 'text/markdown': 'Dispose $a$ and $b$' }, trusted: true }),
      );
      await vi.waitFor(() => {
        expect(disposedTypesetCalls).toEqual(['$a$']);
      });
      disposedTypesetRenderer.dispose();
      releaseDisposedTypeset();
      await dt;
      expect(disposedTypesetCalls).toEqual(['$a$']);
      expect(mathLinkEl!.rel).toBe('');
    } finally {
      if (disposedTypesetRenderer.isAttached) Widget.detach(disposedTypesetRenderer);
      disposedTypesetHost.remove();
    }

    // 3. `allowNamedProperties: true` sets `header.id` directly, and `markdownParser: null` renders safe `<pre>`.
    const namedSanitizer: IRenderMime.ISanitizer = {
      allowNamedProperties: true,
      sanitize: (dirty: string) => dirty,
    };
    const namedRenderer = rendermime
      .clone({ sanitizer: namedSanitizer })
      .createRenderer('text/markdown');
    renderers.push(namedRenderer);
    await namedRenderer.renderModel(
      new MimeModel({ data: { 'text/markdown': '## Named Title' }, trusted: true }),
    );
    expect(namedRenderer.node.querySelector('h2')?.id).toBe('Named-Title');

    const noParser = new SanitizedMarkdown({
      mimeType: 'text/markdown',
      sanitizer: namedSanitizer,
      resolver: null,
      linkHandler: null,
      latexTypesetter: null,
      markdownParser: null,
    });
    renderers.push(noParser);
    await noParser.renderModel(
      new MimeModel({ data: { 'text/markdown': '# Raw <script>pwned=1</script>' }, trusted: true }),
    );
    expect(noParser.node.querySelector('script')).toBeNull();
    expect(noParser.node.querySelector('pre')?.textContent).toBe('# Raw <script>pwned=1</script>');
  });

  it("sizes a frame from its own window's messages only", async () => {
    const node = await render('text/html', '<p>Io</p>', true);
    const frame = node.querySelector('iframe')!;
    const post = (source: MessageEventSource | null, data: unknown) =>
      window.dispatchEvent(new MessageEvent('message', { source, data }));

    post(window, { ganymedeFrame: 'height', height: 500 });
    expect(frame.style.height).toBe('');
    post(frame.contentWindow, { ganymedeFrame: 'height', height: 'tall' });
    expect(frame.style.height).toBe('');
    post(frame.contentWindow, { ganymedeFrame: 'height', height: 120 });
    expect(frame.style.height).toBe('120px');
    post(frame.contentWindow, { ganymedeFrame: 'height', height: 1e9 });
    expect(frame.style.height).toBe(`${MAX_HEIGHT}px`);
  });

  it('allows horizontal scrolling inside frames only when overflowX is auto (#822)', () => {
    expect(frameDocument('<p>narrow</p>')).toContain('overflow:hidden');
    const wide = renderFrame(document.body, '<table></table>', { overflowX: 'auto' });
    try {
      expect(wide.srcdoc).toContain('overflow-x:auto;overflow-y:hidden');
    } finally {
      forgetFrame(wide);
      wide.remove();
    }
  });

  it('pushes live color and scheme updates to existing HTML output frames on theme switches (#856)', async () => {
    document.documentElement.dataset.theme = 'ganymede';
    document.documentElement.dataset.scheme = 'light';
    document.documentElement.style.setProperty('--text', '#1d1d1f');
    const node = await render('text/html', '<p>Live theme output</p>', true);
    const frame = node.querySelector('iframe')!;
    const postMessage = vi.fn();
    Object.defineProperty(frame, 'contentWindow', {
      configurable: true,
      value: { postMessage },
    });
    try {
      expect(frame.style.colorScheme).toBe('light');

      // Switching to Solarized Dark updates the iframe element colorScheme and posts new theme.
      document.documentElement.style.setProperty('--text', '#eee8d5');
      document.documentElement.dataset.theme = 'solarized';
      document.documentElement.dataset.scheme = 'dark';
      await new Promise(resolve => setTimeout(resolve, 0));

      expect(frame.style.colorScheme).toBe('dark');
      expect(postMessage).toHaveBeenLastCalledWith(
        { ganymedeFrame: 'theme', color: '#eee8d5', scheme: 'dark' },
        '*',
      );

      // Switching between two dark themes (Nord Dark) updates text color even when scheme stays dark.
      document.documentElement.style.setProperty('--text', '#eceff4');
      document.documentElement.dataset.theme = 'nord';
      await new Promise(resolve => setTimeout(resolve, 0));

      expect(frame.style.colorScheme).toBe('dark');
      expect(postMessage).toHaveBeenLastCalledWith(
        { ganymedeFrame: 'theme', color: '#eceff4', scheme: 'dark' },
        '*',
      );

      // Disposing stops posting theme updates to the removed frame.
      postMessage.mockClear();
      const renderer = renderers.pop()!;
      renderer.node.remove();
      renderer.dispose();
      document.documentElement.style.setProperty('--text', '#1d1d1f');
      document.documentElement.dataset.theme = 'tahoe';
      document.documentElement.dataset.scheme = 'light';
      await new Promise(resolve => setTimeout(resolve, 0));
      expect(postMessage).not.toHaveBeenCalled();
    } finally {
      document.documentElement.style.removeProperty('--text');
      delete document.documentElement.dataset.theme;
      delete document.documentElement.dataset.scheme;
    }
  });

  it('resyncs theme on frame load when scheme or text color changed before load (#1046)', async () => {
    document.documentElement.dataset.theme = 'ganymede';
    document.documentElement.dataset.scheme = 'light';
    document.documentElement.style.setProperty('--text', '#1d1d1f');
    const renderDetached = async (html: string) => {
      // Render into a detached node (as JupyterLab's OutputArea does): jsdom
      // fires `load` synchronously when an iframe is appended to `document.body`,
      // which would consume the `{ once: true }` listener before we simulate a
      // theme change arriving mid-load.
      const renderer = rendermime.createRenderer('text/html');
      renderers.push(renderer);
      await renderer.renderModel(new MimeModel({ data: { 'text/html': html }, trusted: true }));
      return renderer.node.querySelector('iframe')!;
    };
    try {
      // Scheme and text color change before load.
      const frame = await renderDetached('<p>Loading output</p>');
      const postMessage = vi.fn();
      Object.defineProperty(frame, 'contentWindow', {
        configurable: true,
        value: { postMessage },
      });

      document.documentElement.style.setProperty('--text', '#eee8d5');
      document.documentElement.dataset.theme = 'solarized';
      document.documentElement.dataset.scheme = 'dark';
      // Dispatch load synchronously before the MutationObserver microtask fires.
      frame.dispatchEvent(new Event('load'));

      expect(frame.style.colorScheme).toBe('dark');
      expect(postMessage).toHaveBeenCalledTimes(1);
      expect(postMessage).toHaveBeenCalledWith(
        { ganymedeFrame: 'theme', color: '#eee8d5', scheme: 'dark' },
        '*',
      );

      // Flush the queued observer microtask, then confirm the { once: true } load listener won't fire again.
      await new Promise(resolve => setTimeout(resolve, 0));
      postMessage.mockClear();
      frame.dispatchEvent(new Event('load'));
      expect(postMessage).not.toHaveBeenCalled();

      // Same-polarity switch (only --text changes while scheme stays dark) after the observer fires
      // still resyncs when the frame finishes loading.
      const colorFrame = await renderDetached('<p>Dark theme switch while loading</p>');
      const postMessageColor = vi.fn();
      Object.defineProperty(colorFrame, 'contentWindow', {
        configurable: true,
        value: { postMessage: postMessageColor },
      });

      document.documentElement.style.setProperty('--text', '#eceff4');
      document.documentElement.dataset.theme = 'nord';
      await new Promise(resolve => setTimeout(resolve, 0));
      // Clear the observer's earlier message (which an unloading frame could miss) and fire load.
      postMessageColor.mockClear();

      colorFrame.dispatchEvent(new Event('load'));
      expect(colorFrame.style.colorScheme).toBe('dark');
      expect(postMessageColor).toHaveBeenCalledTimes(1);
      expect(postMessageColor).toHaveBeenCalledWith(
        { ganymedeFrame: 'theme', color: '#eceff4', scheme: 'dark' },
        '*',
      );
    } finally {
      document.documentElement.style.removeProperty('--text');
      delete document.documentElement.dataset.theme;
      delete document.documentElement.dataset.scheme;
    }
  });

  it('skips load-time theme resync when nothing changed or the frame was forgotten (#1046)', async () => {
    document.documentElement.dataset.theme = 'ganymede';
    document.documentElement.dataset.scheme = 'light';
    document.documentElement.style.setProperty('--text', '#1d1d1f');
    try {
      // Unchanged theme/scheme at load does not post a redundant message (rendered
      // detached so the `{ once: true }` load listener is still armed at dispatch).
      const unchangedRenderer = rendermime.createRenderer('text/html');
      renderers.push(unchangedRenderer);
      await unchangedRenderer.renderModel(
        new MimeModel({ data: { 'text/html': '<p>Unchanged</p>' }, trusted: true }),
      );
      const unchangedFrame = unchangedRenderer.node.querySelector('iframe')!;
      const postMessageUnchanged = vi.fn();
      Object.defineProperty(unchangedFrame, 'contentWindow', {
        configurable: true,
        value: { postMessage: postMessageUnchanged },
      });

      unchangedFrame.dispatchEvent(new Event('load'));
      expect(postMessageUnchanged).not.toHaveBeenCalled();

      // Forgotten/disposed frame before load does not post even if the theme changed.
      const forgottenRenderer = rendermime.createRenderer('text/html');
      await forgottenRenderer.renderModel(
        new MimeModel({ data: { 'text/html': '<p>Disposed before load</p>' }, trusted: true }),
      );
      const forgottenFrame = forgottenRenderer.node.querySelector('iframe')!;
      const postMessageForgotten = vi.fn();
      Object.defineProperty(forgottenFrame, 'contentWindow', {
        configurable: true,
        value: { postMessage: postMessageForgotten },
      });
      forgottenRenderer.dispose();

      document.documentElement.style.setProperty('--text', '#eee8d5');
      document.documentElement.dataset.theme = 'solarized';
      document.documentElement.dataset.scheme = 'dark';
      forgottenFrame.dispatchEvent(new Event('load'));
      expect(postMessageForgotten).not.toHaveBeenCalled();
    } finally {
      document.documentElement.style.removeProperty('--text');
      delete document.documentElement.dataset.theme;
      delete document.documentElement.dataset.scheme;
    }
  });

  it('frameDocument bootstrap script applies parent theme messages and ignores non-parent sources (#856)', () => {
    document.documentElement.dataset.scheme = 'light';
    document.documentElement.style.setProperty('--text', '#1d1d1f');
    try {
      const html = frameDocument('<p>Table</p>');
      const doc = new DOMParser().parseFromString(html, 'text/html');
      const scriptText = doc.querySelector('head script')?.textContent ?? '';
      expect(scriptText).toContain("ganymedeFrame !== 'theme'");

      const listeners = new Map<string, ((e: unknown) => void)[]>();
      const addEventListener = (type: string, fn: (e: unknown) => void) => {
        const list = listeners.get(type) ?? [];
        list.push(fn);
        listeners.set(type, list);
      };
      const fakeParent = { postMessage: vi.fn() };
      const FakeResizeObserver = class {
        observe() {}
      };
      // Execute the frame's bootstrap script against the parsed frame document.
      const runBootstrap = new Function(
        'document',
        'parent',
        'addEventListener',
        'ResizeObserver',
        scriptText,
      ) as (
        d: Document,
        p: typeof fakeParent,
        ael: typeof addEventListener,
        ro: typeof FakeResizeObserver,
      ) => void;
      runBootstrap(doc, fakeParent, addEventListener, FakeResizeObserver);

      const dispatchMessage = (source: unknown, data: unknown) => {
        for (const fn of listeners.get('message') ?? []) fn({ source, data });
      };

      // Messages from non-parent sources must be ignored.
      dispatchMessage({}, { ganymedeFrame: 'theme', color: '#ff0000', scheme: 'dark' });
      expect(doc.querySelector('meta[name="color-scheme"]')?.getAttribute('content')).toBe('light');
      expect(doc.documentElement.style.color).toBe('');
      expect(doc.body.style.color).toBe('');

      // Parent theme message updates color-scheme meta, root style, and body text color.
      dispatchMessage(fakeParent, { ganymedeFrame: 'theme', color: '#eceff4', scheme: 'dark' });
      expect(doc.querySelector('meta[name="color-scheme"]')?.getAttribute('content')).toBe('dark');
      expect(doc.documentElement.style.colorScheme).toBe('dark');
      expect(doc.documentElement.style.color).toBe('rgb(236, 239, 244)');
      expect(doc.body.style.color).toBe('rgb(236, 239, 244)');

      // Switching back to a light theme updates again.
      dispatchMessage(fakeParent, { ganymedeFrame: 'theme', color: '#073642', scheme: 'light' });
      expect(doc.querySelector('meta[name="color-scheme"]')?.getAttribute('content')).toBe('light');
      expect(doc.documentElement.style.colorScheme).toBe('light');
      expect(doc.body.style.color).toBe('rgb(7, 54, 66)');
    } finally {
      document.documentElement.style.removeProperty('--text');
      delete document.documentElement.dataset.scheme;
    }
  });
});
