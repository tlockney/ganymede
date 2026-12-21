/**
 * Vega-Lite and Vega outputs (ganymede#1096): charts from altair (server
 * Python or Pyodide) and any kernel that emits `application/vnd.vegalite.v5+json`,
 * `.v6+json`, or `application/vnd.vega.v5+json`, `.v6+json`.
 *
 * JupyterLab's own `@jupyterlab/vega5-extension` pins vega 5 and vega-lite 5
 * (and vega-embed), which would bundle a second copy of both next to the vega 6
 * the app already carries for `jupyter.chart`. So this renders with the app's
 * vega and vega-lite directly: the spec compiles to an SVG string, and the
 * SVG shows as an `<img>` through the same renderer that draws SVG outputs,
 * so it follows the theme's text color and runs no script. Both libraries are
 * imported on the first chart, not at startup, and nothing is fetched from a
 * CDN. A spec that loads data from a URL (`data.url`) fetches it only when the
 * output is trusted; a relative URL resolves against the notebook's folder
 * through the rendermime resolver, as `@jupyterlab/vega5-extension` does. When
 * the data can't load (untrusted, or the fetch fails) and the bundle also has
 * the kernel's own `image/svg+xml` (cdp-kernel's `jupyter.chart(spec,
 * {spec: true})` sends both), that SVG is shown instead of an empty chart.
 *
 * Expressions run in vega-interpreter's AST interpreter, never through
 * `new Function`: Quick Look's preview.html has a CSP without
 * 'unsafe-eval', and a notebook's expressions are untrusted code that must
 * not run in the app's page.
 */
import type { IRenderMimeRegistry } from '@jupyterlab/rendermime';
import { MimeModel } from '@jupyterlab/rendermime';
import type { IRenderMime } from '@jupyterlab/rendermime-interfaces';
import { Widget } from '@lumino/widgets';
import { ImageSVG } from './output-frames';

export const VEGA_LITE_MIMES = [
  'application/vnd.vegalite.v5+json',
  'application/vnd.vegalite.v6+json',
];
export const VEGA_MIMES = ['application/vnd.vega.v5+json', 'application/vnd.vega.v6+json'];

/**
 * Text, axes and grid take the page's text color (`currentColor`, which the
 * SVG's `color` sets), so a chart reads in both themes. A spec's own `config`
 * wins over these.
 */
export const THEME_CONFIG = {
  background: null,
  title: { color: 'currentColor', subtitleColor: 'currentColor' },
  axis: {
    domainColor: 'currentColor',
    tickColor: 'currentColor',
    labelColor: 'currentColor',
    titleColor: 'currentColor',
    gridColor: 'currentColor',
    gridOpacity: 0.2,
  },
  legend: { labelColor: 'currentColor', titleColor: 'currentColor' },
  header: { labelColor: 'currentColor', titleColor: 'currentColor' },
  view: { stroke: 'currentColor', strokeOpacity: 0.3 },
  style: { 'guide-label': { fill: 'currentColor' }, 'guide-title': { fill: 'currentColor' } },
};

/** The spec from a mime bundle's value: an object, or the JSON text of one. */
export function parseSpec(value: unknown): Record<string, unknown> {
  const spec = typeof value === 'string' ? JSON.parse(value) : value;
  if (!spec || typeof spec !== 'object' || Array.isArray(spec)) {
    throw new Error('The chart spec is not a JSON object.');
  }
  return spec as Record<string, unknown>;
}

/** Whether a spec loads data from a URL: a `data` entry with a `url`, at any depth. */
export function specLoadsUrl(node: unknown): boolean {
  if (Array.isArray(node)) return node.some(specLoadsUrl);
  if (!node || typeof node !== 'object') return false;
  for (const [key, child] of Object.entries(node)) {
    if (key === 'data') {
      const entries = Array.isArray(child) ? child : [child];
      if (entries.some(e => e && typeof e === 'object' && 'url' in e)) return true;
    }
    if (specLoadsUrl(child)) return true;
  }
  return false;
}

export interface VegaDrawOptions {
  /** The notebook's resolver, for relative data URLs (trusted outputs only). */
  resolver?: IRenderMime.IResolver | null;
  /** Called when a data load fails (Vega itself swallows it into an empty dataset). */
  onDataError?: (error: unknown) => void;
}

/** `spec` drawn as an SVG string. */
export async function vegaToSVG(
  mimeType: string,
  value: unknown,
  trusted: boolean,
  options: VegaDrawOptions = {},
): Promise<string> {
  const spec = parseSpec(value);
  const [vega, vegaLite, { expressionInterpreter }] = await Promise.all([
    import('vega'),
    import('vega-lite'),
    import('vega-interpreter'),
  ]);
  const lite = mimeType.startsWith('application/vnd.vegalite.');
  const config = THEME_CONFIG as never;
  const vegaSpec = lite ? vegaLite.compile(spec as never, { config }).spec : spec;
  // `ast: true` keeps expressions as syntax trees for the interpreter.
  const runtime = vega.parse(vegaSpec as never, lite ? undefined : (config as never), {
    ast: true,
  } as never);
  const loader = vega.loader();
  const sanitize = loader.sanitize.bind(loader);
  const load = loader.load.bind(loader);
  if (trusted) {
    const { resolver } = options;
    loader.sanitize = async (uri, opts) => {
      if (resolver?.isLocal?.(uri)) {
        uri = await resolver.getDownloadUrl(await resolver.resolveUrl(uri));
      }
      return sanitize(uri, opts);
    };
  } else {
    // An untrusted output may not make the app fetch anything. Every load,
    // data or image mark, goes through `sanitize`, so rejecting there blocks both.
    loader.sanitize = () => Promise.reject(new Error('Loading data needs a trusted notebook.'));
  }
  loader.load = async (uri, opts) => {
    try {
      return await load(uri, opts);
    } catch (err) {
      options.onDataError?.(err);
      throw err;
    }
  };
  const view = new vega.View(runtime, {
    renderer: 'none',
    loader,
    logLevel: vega.Warn,
    expr: expressionInterpreter as never,
  } as never);
  try {
    return await view.toSVG();
  } finally {
    view.finalize();
  }
}

/** A Vega or Vega-Lite bundle as a chart; a spec that fails shows why. */
export class RenderedVega extends Widget implements IRenderMime.IRenderer {
  readonly mimeType: string;
  private _svg: ImageSVG;
  private _resolver: IRenderMime.IResolver | null;
  /** Counts renderModel calls so an older, slower one can't overwrite a newer. */
  private _generation = 0;

  constructor(options: IRenderMime.IRendererOptions) {
    super();
    this.mimeType = options.mimeType;
    this._resolver = options.resolver;
    this.addClass('jp-RenderedVega');
    this._svg = new ImageSVG({ ...options, mimeType: 'image/svg+xml' });
    this.node.appendChild(this._svg.node);
  }

  async renderModel(model: IRenderMime.IMimeModel): Promise<void> {
    const generation = ++this._generation;
    const current = () => !this.isDisposed && generation === this._generation;
    const drawSVG = (svg: string) =>
      this._svg.renderModel(new MimeModel({ data: { 'image/svg+xml': svg }, trusted: true }));
    try {
      const value = model.data[this.mimeType];
      const kernelSVG = model.data['image/svg+xml'];
      const fallback = typeof kernelSVG === 'string' && kernelSVG ? kernelSVG : null;
      const loadsUrl = specLoadsUrl(parseSpec(value));
      const untrustedData = !model.trusted && loadsUrl;
      let dataError: string | null = null;
      let svg: string | null = null;
      // The kernel's SVG has the data in it; an untrusted spec can't load its own.
      if (!(untrustedData && fallback)) {
        svg = await vegaToSVG(this.mimeType, value, model.trusted, {
          resolver: this._resolver,
          onDataError: err => (dataError = err instanceof Error ? err.message : String(err)),
        });
      }
      if (!current()) return;
      this._clear();
      this._svg.node.hidden = false;
      if (svg === null || (dataError !== null && fallback)) {
        await drawSVG(fallback!);
        return;
      }
      await drawSVG(svg);
      if (untrustedData)
        this._show('jp-RenderedVega-note', "Data not loaded: this notebook isn't trusted.");
      else if (dataError !== null)
        this._show('jp-RenderedVega-note', `Data didn't load: ${dataError}`);
    } catch (err) {
      if (!current()) return;
      this._svg.node.hidden = true;
      this._clear();
      this._show(
        'jp-RenderedVega-error',
        `Cannot draw this chart: ${err instanceof Error ? err.message : String(err)}`,
      );
    }
  }

  private _clear(): void {
    this.node
      .querySelectorAll('.jp-RenderedVega-error, .jp-RenderedVega-note')
      .forEach(n => n.remove());
  }

  private _show(className: string, text: string): void {
    const el = document.createElement('pre');
    el.className = className;
    el.textContent = text;
    this.node.appendChild(el);
  }

  override dispose(): void {
    this._svg.dispose();
    super.dispose();
  }
}

/** Adds the Vega and Vega-Lite renderers, just ahead of HTML as tables are. */
export function installVegaOutput(registry: IRenderMimeRegistry): void {
  const html = registry.getRank('text/html') ?? 50;
  registry.addFactory(
    {
      safe: true,
      mimeTypes: [...VEGA_LITE_MIMES, ...VEGA_MIMES],
      createRenderer: options => new RenderedVega(options),
    },
    html - 1,
  );
}
