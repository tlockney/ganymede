import '../test/notebook-env';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { Contents } from '@jupyterlab/services';
import { MimeModel } from '@jupyterlab/rendermime';
import type { IRenderMime } from '@jupyterlab/rendermime-interfaces';

// The renderers the app swaps into JupyterLab's registry, rendered for
// real in jsdom. jsdom doesn't run a frame's srcdoc, so what the frame
// does once loaded is left to the end-to-end suite.

const { createRendermime } = await import('./jupyterlab');
const {
  FRAME_CSP,
  MAX_HEIGHT,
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
