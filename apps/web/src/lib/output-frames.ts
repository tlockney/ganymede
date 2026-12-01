/**
 * Trusted HTML and JavaScript outputs, each in its own sandboxed iframe
 * (#35), after nteract's design (runtimed/runt, `docs/adr/output-frame-security.md`).
 *
 * JupyterLab renders them in the app's own document, where they could read
 * the token in sessionStorage, call the server with the login cookie, and,
 * in the Apple apps, reach the web view's message handlers. Here the frame
 * has `sandbox` without `allow-same-origin`, so its origin is opaque: no
 * cookies, storage or DOM of the app. Content goes in through `srcdoc`;
 * messages out carry only the frame's height (checked against the frame's
 * own window before it is used), and messages in carry only live theme
 * updates (`color` and `scheme`, checked against `e.source === parent`
 * inside the frame).
 *
 * Untrusted HTML still renders in the page through JupyterLab's sanitizer,
 * and Markdown outputs are always sanitized, since trusted Markdown would
 * otherwise run its HTML's scripts in the page. SVG renders as an `<img>`,
 * where scripts don't run and nothing else loads, so it shows untrusted
 * too: JupyterLab shows "Cannot display an untrusted SVG" instead, which
 * hides every SVG plot in a notebook made elsewhere (#133). The image gets
 * the page's text color for `currentColor`, so charts that draw their text
 * and axes in it stay legible in dark mode (#366).
 */
import {
  RenderedHTML,
  RenderedJavaScript,
  RenderedMarkdown,
  RenderedSVG,
  hardenAnchorLinks,
  renderHTML,
  renderMarkdown,
  renderSVG,
  type IRenderMimeRegistry,
} from '@jupyterlab/rendermime';
import type { IRenderMime } from '@jupyterlab/rendermime-interfaces';
import type { Message } from '@lumino/messaging';
import { extractMarkdownMath, hydrateMathPlaceholders } from './markdown-math';

/** What a frame may do. Never `allow-same-origin`. */
export const FRAME_SANDBOX =
  'allow-scripts allow-downloads allow-forms allow-pointer-lock allow-popups allow-popups-to-escape-sandbox';

/**
 * The frame's own policy: scripts and styles inline or from HTTPS, as
 * plotting libraries load from CDNs; no `<base>` and no form posts.
 */
export const FRAME_CSP = [
  "default-src https: data: blob: 'unsafe-inline' 'unsafe-eval'",
  'img-src * data: blob:',
  'media-src * data: blob:',
  "base-uri 'none'",
  "form-action 'none'",
].join('; ');

/**
 * The tallest a frame grows, so a runaway output can't grow the page
 * forever. Content past it scrolls inside the frame (#795).
 */
export const MAX_HEIGHT = 20_000;

/** Theme values the frame's body copies from the page when it renders. */
const THEME_VARS: [string, string][] = [
  ['color', '--jp-content-font-color1'],
  ['font-family', '--jp-content-font-family'],
  ['font-size', '--jp-content-font-size1'],
];

/** The app's active scheme, respecting forced Light/Dark overrides (#856) before OS fallback. */
function colorScheme(): 'dark' | 'light' {
  const active = document.documentElement.dataset.scheme;
  if (active === 'dark' || active === 'light') return active;
  return window.matchMedia?.('(prefers-color-scheme: dark)').matches ? 'dark' : 'light';
}

function safeCssColor(node?: Element): string {
  return textColor(node).replace(/[<>;{}]/g, '');
}

export interface FrameOptions {
  /** Horizontal overflow behavior inside the frame; defaults to `'hidden'`. */
  overflowX?: 'hidden' | 'auto';
}

/**
 * The frame document: the policy, the page's text style, a sizer, then the
 * content. The document hides overflow by default, so an output that fits
 * shows no scrollbar; once the content is taller than `MAX_HEIGHT`, the sizer
 * lets it scroll vertically, since the frame stops growing there. It stays
 * scrollable: content whose height follows its width (an aspect-ratio box)
 * can be over the cap without a classic scrollbar and under it with one,
 * and switching back would flip the scrollbar on and off for good. Content
 * that fits again shows no scrollbar anyway.
 */
export function frameDocument(body: string, options?: FrameOptions, host?: Element): string {
  const source =
    host?.closest('.notebook-page') ??
    document.querySelector('.notebook-page') ??
    (host?.isConnected ? host : null) ??
    document.body;
  const style = getComputedStyle(source);
  const bodyStyle = source === document.body ? style : getComputedStyle(document.body);
  const theme = THEME_VARS.map(([prop, v]) => {
    const value =
      prop === 'color'
        ? textColor(host)
        : style.getPropertyValue(v).trim() || bodyStyle.getPropertyValue(v).trim();
    return value ? `${prop}:${value.replace(/[<>;{}]/g, '')};` : '';
  }).join('');
  const scheme = colorScheme();
  const overflow =
    options?.overflowX === 'auto' ? 'overflow-x:auto;overflow-y:hidden' : 'overflow:hidden';
  return `<!doctype html><html><head><meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="${FRAME_CSP}">
<meta name="color-scheme" content="${scheme}">
<style>html,body{margin:0;padding:0;${overflow};background:transparent}body{${theme}}#root{display:flow-root}</style>
<script>
(function () {
  var pendingTheme = null;
  var applyTheme = function (color, scheme) {
    if (scheme === 'light' || scheme === 'dark') {
      document.documentElement.style.colorScheme = scheme;
      var meta = document.querySelector('meta[name="color-scheme"]');
      if (meta) meta.setAttribute('content', scheme);
    }
    if (typeof color === 'string') {
      document.documentElement.style.color = color;
      if (document.body) document.body.style.color = color;
    }
  };
  addEventListener('message', function (e) {
    if (e.source !== parent || !e.data || e.data.ganymedeFrame !== 'theme') return;
    pendingTheme = e.data;
    applyTheme(e.data.color, e.data.scheme);
  });
  addEventListener('DOMContentLoaded', function () {
    if (pendingTheme) applyTheme(pendingTheme.color, pendingTheme.scheme);
    var root = document.getElementById('root');
    var scrolls = false;
    var post = function () {
      var height = Math.ceil(root.getBoundingClientRect().height);
      if (!scrolls && height > ${MAX_HEIGHT}) {
        scrolls = true;
        document.documentElement.style.overflowY = 'auto';
      }
      parent.postMessage({ ganymedeFrame: 'height', height: height }, '*');
    };
    new ResizeObserver(post).observe(root);
    addEventListener('load', post);
  });
})();
</script></head><body><div id="root">${body}</div></body></html>`;
}

/** A JavaScript output's frame body: `element` is its node, as in Jupyter. */
export function javascriptBody(code: string): string {
  // JSON with `<` escaped can't close the script element.
  const source = JSON.stringify(code).replace(/</g, '\\u003c');
  return `<div id="output"></div><script>var element = document.getElementById('output');
(0, eval)(${source});</script>`;
}

/** Frames on screen; a message counts only from one of their windows. */
const frames = new Set<HTMLIFrameElement>();

function syncFrameTheme(frame: HTMLIFrameElement): void {
  const scheme = colorScheme();
  const color = safeCssColor(frame);
  frame.style.colorScheme = scheme;
  frame.contentWindow?.postMessage({ ganymedeFrame: 'theme', color, scheme }, '*');
}

function onMessage(event: MessageEvent): void {
  if (!event.source) return;
  let frame: HTMLIFrameElement | undefined;
  for (const f of frames) if (f.contentWindow === event.source) frame = f;
  const data = event.data as { ganymedeFrame?: unknown; height?: unknown } | null;
  if (!frame || typeof data !== 'object' || data === null || data.ganymedeFrame !== 'height')
    return;
  const { height } = data;
  if (typeof height !== 'number' || !Number.isFinite(height) || height < 0) return;
  frame.style.height = `${Math.min(height, MAX_HEIGHT)}px`;
}

/** Puts a sandboxed frame showing `body` in `host`. */
export function renderFrame(
  host: HTMLElement,
  body: string,
  options?: FrameOptions,
): HTMLIFrameElement {
  if (frames.size === 0) window.addEventListener('message', onMessage);
  const frame = document.createElement('iframe');
  const initialScheme = colorScheme();
  const initialColor = safeCssColor(host);
  frame.className = 'gn-OutputFrame';
  frame.setAttribute('sandbox', FRAME_SANDBOX);
  frame.setAttribute('referrerpolicy', 'no-referrer');
  frame.srcdoc = frameDocument(body, options, host);
  // The same scheme on the element as in its document, or the browser
  // paints the frame an opaque background.
  frame.style.colorScheme = initialScheme;
  frames.add(frame);
  ensureThemeObserver();
  frame.addEventListener(
    'load',
    () => {
      if (!frames.has(frame)) return;
      if (colorScheme() !== initialScheme || safeCssColor(frame) !== initialColor) {
        syncFrameTheme(frame);
      }
    },
    { once: true },
  );
  host.appendChild(frame);
  return frame;
}

/** Stops listening to a frame, and to all once none are left. */
export function forgetFrame(frame: HTMLIFrameElement | undefined): void {
  if (!frame || !frames.delete(frame)) return;
  if (frames.size === 0) window.removeEventListener('message', onMessage);
  maybeDisconnectThemeObserver();
}

/** Trusted HTML in a frame; untrusted HTML sanitized in the page, as before. */
export class FramedHTML extends RenderedHTML {
  private _frame?: HTMLIFrameElement;

  override render(model: IRenderMime.IMimeModel): Promise<void> {
    forgetFrame(this._frame);
    this._frame = undefined;
    if (!model.trusted) return super.render(model);
    this._frame = renderFrame(this.node, String(model.data[this.mimeType]));
    return Promise.resolve();
  }

  override dispose(): void {
    forgetFrame(this._frame);
    super.dispose();
  }
}

/** Trusted JavaScript in a frame; untrusted waits for a click, then runs in a frame too. */
export class FramedJavaScript extends RenderedJavaScript {
  private _frame?: HTMLIFrameElement;

  override render(model: IRenderMime.IMimeModel): Promise<void> {
    forgetFrame(this._frame);
    this._frame = undefined;
    const code = String(model.data[this.mimeType] ?? '');
    const run = () => {
      this.node.textContent = '';
      this._frame = renderFrame(this.node, javascriptBody(code));
    };
    if (model.trusted) {
      run();
      return Promise.resolve();
    }
    const trans = this.translator.load('jupyterlab');
    const pre = document.createElement('pre');
    pre.textContent = trans.__(
      'Are you sure that you want to run arbitrary Javascript within your JupyterLab session?',
    );
    const button = document.createElement('button');
    button.textContent = trans.__('Run');
    button.onclick = run;
    this.node.append(pre, button);
    return Promise.resolve();
  }

  override dispose(): void {
    forgetFrame(this._frame);
    super.dispose();
  }
}

function addHeaderAnchors(node: HTMLElement, allowNamedProperties: boolean): void {
  const doc = node.ownerDocument;
  for (const tag of ['h1', 'h2', 'h3', 'h4', 'h5', 'h6']) {
    for (const header of node.getElementsByTagName(tag)) {
      const headerId = renderMarkdown.createHeaderId(header);
      if (allowNamedProperties) {
        header.id = headerId;
      } else {
        header.setAttribute('data-jupyter-id', headerId);
      }
      const anchor = doc.createElement('a');
      anchor.target = '_self';
      anchor.textContent = '¶';
      anchor.href = `#${headerId}`;
      anchor.classList.add('jp-InternalAnchorLink');
      header.appendChild(anchor);
    }
  }
}

/**
 * Markdown cells and outputs, always sanitized, with Pandoc inline `$...$`
 * rules and per-expression MathJax typesetting so currency `$` never turns
 * into math.
 */
export class SanitizedMarkdown extends RenderedMarkdown {
  private _renderSeq = 0;
  private _lastRender: Promise<void> = Promise.resolve();
  private _pendingMath: HTMLElement[] = [];

  override render(model: IRenderMime.IMimeModel): Promise<void> {
    const seq = ++this._renderSeq;
    const source = String(model.data[this.mimeType] ?? '');
    const run = this._renderSanitized(source, seq);
    this._lastRender = run.catch(() => {});
    return run;
  }

  override onAfterAttach(_msg: Message): void {
    // Do not call `super.onAfterAttach`: upstream runs `latexTypesetter.typeset(this.node)`
    // across the whole host, which lets MathJax's `$...$` scanner capture literal currency `$`.
    const seq = this._renderSeq;
    void this._lastRender.then(() => this._typesetPending(seq)).catch(console.warn);
  }

  private async _renderSanitized(source: string, seq: number): Promise<void> {
    this._pendingMath = [];
    if (!source) {
      this.node.textContent = '';
      return;
    }

    if (!this.markdownParser) {
      const pre = this.node.ownerDocument.createElement('pre');
      pre.textContent = source;
      this.node.replaceChildren(pre);
      return;
    }

    const extracted = extractMarkdownMath(source);
    const html = await this.markdownParser.render(extracted.text);
    if (seq !== this._renderSeq || this.isDisposed) return;

    await renderHTML({
      host: this.node,
      source: html,
      trusted: false,
      sanitizer: this.sanitizer,
      resolver: this.resolver,
      linkHandler: this.linkHandler,
      shouldTypeset: false,
      latexTypesetter: null,
      translator: this.translator,
    });
    if (seq !== this._renderSeq || this.isDisposed) return;

    this._pendingMath = hydrateMathPlaceholders(this.node, extracted);
    addHeaderAnchors(this.node, this.sanitizer.allowNamedProperties ?? false);

    if (this.isAttached && this._pendingMath.length > 0) {
      await this._typesetPending(seq);
    }
  }

  private async _typesetPending(seq: number): Promise<void> {
    if (seq !== this._renderSeq || !this.isAttached) return;
    if (!this.latexTypesetter) {
      this._pendingMath = [];
      return;
    }
    const nodes = this._pendingMath.splice(0);
    if (nodes.length === 0) return;

    for (let i = 0; i < nodes.length; i++) {
      const node = nodes[i]!;
      if (!node.isConnected) {
        // Widget was detached mid-typeset; keep remaining nodes for a future attach.
        this._pendingMath.unshift(...nodes.slice(i));
        return;
      }
      await Promise.resolve(this.latexTypesetter.typeset(node));
      if (seq !== this._renderSeq || this.isDisposed) return;
      hardenAnchorLinks(node, this.resolver);
    }
  }
}

/**
 * The color an SVG's `currentColor` takes: the notebook's text color.
 *
 * In an `<img>` the SVG inherits nothing from the page, so `currentColor`
 * is black, and charts that draw text and axes in it (Observable Plot, D3's
 * axes) vanish on a dark background. A `color` presentation attribute on
 * the root element gives them the page's text color, as an inline SVG
 * would get; any `color` the SVG sets in its own styles still wins, since
 * presentation attributes have the lowest priority.
 */
function textColor(node?: Element): string {
  const page = node?.closest('.notebook-page') ?? document.querySelector('.notebook-page');
  if (page) {
    const value = getComputedStyle(page).getPropertyValue('--jp-content-font-color1').trim();
    if (value && !value.startsWith('var(')) return value;
  }
  const themeText = getComputedStyle(document.documentElement).getPropertyValue('--text').trim();
  if (themeText && !themeText.startsWith('var(')) return themeText;
  for (const el of [node?.isConnected ? node : null, document.body]) {
    if (!el) continue;
    const value = getComputedStyle(el).getPropertyValue('--jp-content-font-color1').trim();
    if (value && !value.startsWith('var(')) return value;
  }
  return '';
}

/** `source` with `color` on its root `<svg>`, or unchanged if it has one or doesn't parse. */
export function withTextColor(source: string, color: string): string {
  if (!color) return source;
  // As renderSVG does: a root without the SVG namespace parses as plain XML.
  if (source.search('<svg[^>]+xmlns=[^>]+svg') < 0)
    source = source.replace('<svg', '<svg xmlns="http://www.w3.org/2000/svg"');
  const doc = new DOMParser().parseFromString(source, 'image/svg+xml');
  const root = doc.documentElement;
  if (doc.getElementsByTagName('parsererror').length > 0 || root.localName !== 'svg') return source;
  if (root.hasAttribute('color')) return source;
  root.setAttribute('color', color);
  return new XMLSerializer().serializeToString(doc);
}

/** SVG renderers on screen, recolored when the theme changes. */
const svgs = new Set<ImageSVG>();
let themeObserver: MutationObserver | undefined;

function ensureThemeObserver(): void {
  if (themeObserver) return;
  // `useJupyterLabTheme` sets `data-jp-theme-light` on `<body>`, and
  // `applyTheme` updates `data-theme` and `data-scheme` on `<html>` (#856),
  // so switching themes or forced Light/Dark updates both SVGs and live frames.
  themeObserver = new MutationObserver(() => {
    for (const s of svgs) void s.recolor();
    for (const f of frames) syncFrameTheme(f);
  });
  themeObserver.observe(document.body, {
    attributes: true,
    attributeFilter: ['data-jp-theme-light'],
  });
  themeObserver.observe(document.documentElement, {
    attributes: true,
    attributeFilter: ['data-theme', 'data-scheme'],
  });
}

function maybeDisconnectThemeObserver(): void {
  if (svgs.size > 0 || frames.size > 0) return;
  themeObserver?.disconnect();
  themeObserver = undefined;
}

function watchTheme(svg: ImageSVG): void {
  svgs.add(svg);
  ensureThemeObserver();
}

function unwatchTheme(svg: ImageSVG): void {
  if (!svgs.delete(svg)) return;
  maybeDisconnectThemeObserver();
}

/** SVG as an `<img>`, trusted or not, its `currentColor` the page's text color. */
export class ImageSVG extends RenderedSVG {
  private _model?: IRenderMime.IMimeModel;

  override render(model: IRenderMime.IMimeModel): Promise<void> {
    this._model = model;
    watchTheme(this);
    return this._draw();
  }

  /** Draws the SVG again in the current theme's text color. */
  recolor(): Promise<void> {
    return this._model ? this._draw() : Promise.resolve();
  }

  private _draw(): Promise<void> {
    const model = this._model!;
    const metadata = model.metadata[this.mimeType] as { unconfined?: boolean } | undefined;
    this.node.textContent = '';
    return renderSVG({
      host: this.node,
      source: withTextColor(String(model.data[this.mimeType] ?? ''), textColor(this.node)),
      trusted: true,
      unconfined: metadata?.unconfined,
      translator: this.translator,
    });
  }

  override dispose(): void {
    unwatchTheme(this);
    super.dispose();
  }
}

/** Replaces the registry's HTML, JavaScript, Markdown and SVG renderers, keeping their ranks. */
export function installOutputFrames(registry: IRenderMimeRegistry): void {
  const replace = (
    mimeTypes: string[],
    safe: boolean,
    create: (options: IRenderMime.IRendererOptions) => IRenderMime.IRenderer,
  ) =>
    registry.addFactory(
      { safe, mimeTypes, createRenderer: create },
      registry.getRank(mimeTypes[0]!),
    );
  replace(['text/html'], true, options => new FramedHTML(options));
  replace(['text/javascript', 'application/javascript'], false, o => new FramedJavaScript(o));
  replace(['text/markdown'], true, options => new SanitizedMarkdown(options));
  replace(['image/svg+xml'], true, options => new ImageSVG(options));
}
