import '../test/notebook-env';
import { describe, expect, it } from 'vitest';
import type * as nbformat from '@jupyterlab/nbformat';
import type { Contents } from '@jupyterlab/services';
import { createRendermime } from './jupyterlab';
import { chartTargetFromOutput } from './expanded-view';

const rendermime = createRendermime('Io.ipynb', {} as Contents.IManager);
const LITE = 'application/vnd.vegalite.v5+json';
const VEGA = 'application/vnd.vega.v5+json';

const output = (data: nbformat.IMimeBundle): nbformat.IDisplayData => ({
  output_type: 'display_data',
  data,
  metadata: {},
});
const chart = (data: nbformat.IMimeBundle, trusted = true) =>
  chartTargetFromOutput({ output: output(data), trusted, rendermime });
const lite = { mark: 'bar', data: { values: [{ a: 1 }] } };

describe('chartTargetFromOutput (#1399)', () => {
  it('opens a Vega-Lite object spec', () => {
    const target = chart({ [LITE]: lite });
    expect(target).toMatchObject({
      kind: 'chart',
      title: 'Chart',
      mimeType: LITE,
      trusted: true,
      rendermime,
    });
  });

  it('opens a Vega spec', () => {
    expect(chart({ [VEGA]: { marks: [] } })).toMatchObject({ kind: 'chart', mimeType: VEGA });
  });

  it('opens a spec sent as JSON text, and reads its title', () => {
    const target = chart({ [LITE]: JSON.stringify({ ...lite, title: 'Moons' }) });
    expect(target?.title).toBe('Chart · Moons');
  });

  it('prefers Vega-Lite, then the order the renderer ranks them', () => {
    expect(chart({ [VEGA]: {}, [LITE]: lite })?.mimeType).toBe(LITE);
    expect(chart({ 'application/vnd.vegalite.v6+json': lite, [LITE]: lite })?.mimeType).toBe(LITE);
  });

  it('titles from a string title, title.text, or neither', () => {
    expect(chart({ [LITE]: { ...lite, title: '  Orbits  ' } })?.title).toBe('Chart · Orbits');
    expect(chart({ [LITE]: { ...lite, title: { text: ' Periods ' } } })?.title).toBe(
      'Chart · Periods',
    );
    expect(chart({ [LITE]: lite })?.title).toBe('Chart');
  });

  it('joins the lines of an array title with a space', () => {
    expect(chart({ [LITE]: { ...lite, title: ['Orbit', ' periods '] } })?.title).toBe(
      'Chart · Orbit periods',
    );
    expect(chart({ [LITE]: { ...lite, title: { text: ['a', 'b'] } } })?.title).toBe('Chart · a b');
  });

  it('opens no chart for a bundle the table renderer draws', () => {
    const table = { schema: { fields: [{ name: 'a' }] }, data: [{ a: 1 }] };
    expect(chart({ 'application/vnd.dataresource+json': table, [LITE]: lite })).toBeUndefined();
  });

  it('ignores an empty or non-string title', () => {
    expect(chart({ [LITE]: { ...lite, title: '   ' } })?.title).toBe('Chart');
    expect(chart({ [LITE]: { ...lite, title: { text: '' } } })?.title).toBe('Chart');
    expect(chart({ [LITE]: { ...lite, title: { text: 5 } } })?.title).toBe('Chart');
    expect(chart({ [LITE]: { ...lite, title: 7 } })?.title).toBe('Chart');
    expect(chart({ [LITE]: { ...lite, title: [1, 2] } })?.title).toBe('Chart');
  });

  it('still opens a spec that does not parse, for the renderer to explain', () => {
    expect(chart({ [LITE]: '{not json' })?.title).toBe('Chart');
  });

  it('returns undefined for an output that is not a chart', () => {
    expect(chart({ 'text/plain': 'x' })).toBeUndefined();
    expect(
      chartTargetFromOutput({
        output: { output_type: 'stream', name: 'stdout', text: 'x' },
        trusted: true,
        rendermime,
      }),
    ).toBeUndefined();
  });

  it("keeps the whole bundle, so the kernel's SVG fallback stays", () => {
    const svg = '<svg xmlns="http://www.w3.org/2000/svg"/>';
    const target = chart({ [LITE]: lite, 'image/svg+xml': svg, 'text/plain': 'x' }, false);
    expect(target?.data['image/svg+xml']).toBe(svg);
    expect(target?.trusted).toBe(false);
  });
});
