import { readFileSync } from 'node:fs';
import { describe, expect, it } from 'vitest';
import {
  DEFAULT_THEME_ID,
  PAGE_TOKEN_CSS_VARS,
  THEMES,
  catalogTheme,
  themePageVariables,
  type CatalogTheme,
  type Scheme,
} from '../lib/app-theme';
import { ansiRunClass, parseAnsi } from '../lib/ansi';

/*
 * Text contrast computed from the stylesheets and theme catalog (#799, #856):
 * --on-accent on the filled accent, the accent as text (links, insert and
 * text buttons), execution prompts, and text on the orange fill (#802), in
 * light and dark across every built-in theme, each at WCAG AA's 4.5:1 for
 * text. A change to a token, a color or an opacity in these rules fails here.
 * #845's review added the accent's own contrast as a non-text indicator (3:1)
 * and the text a fill on a parent draws.
 */

const AA = 4.5;
const AAA = 7.0;

type Rule = { selector: string; media: string | null; decls: Map<string, string> };

/** The rules of a stylesheet, with the media query each sits in. */
function parseRules(css: string): Rule[] {
  const src = css.replace(/\/\*[\s\S]*?\*\//g, '');
  const rules: Rule[] = [];
  let i = 0;
  const block = (media: string | null) => {
    while (i < src.length) {
      const open = src.indexOf('{', i);
      const close = src.indexOf('}', i);
      if (close !== -1 && (open === -1 || close < open)) {
        i = close + 1;
        return;
      }
      if (open === -1) return;
      const prelude = src.slice(i, open).trim();
      i = open + 1;
      if (prelude.startsWith('@')) {
        block(prelude);
        continue;
      }
      const end = src.indexOf('}', i);
      const decls = new Map<string, string>();
      for (const d of src.slice(i, end).split(';')) {
        const colon = d.indexOf(':');
        if (colon > 0) decls.set(d.slice(0, colon).trim(), d.slice(colon + 1).trim());
      }
      i = end + 1;
      for (const selector of prelude.split(',')) {
        rules.push({ selector: selector.trim().replace(/\s+/g, ' '), media, decls });
      }
    }
  };
  block(null);
  return rules;
}

const sheet = (name: string) => parseRules(readFileSync(new URL(name, import.meta.url), 'utf8'));
const app = sheet('./app.css');
const jupyter = sheet('./jupyter.css');

const DARK = '@media (prefers-color-scheme: dark)';
const schemes: Scheme[] = ['light', 'dark'];

const isDarkSchemeRoot = (r: Rule) =>
  r.media === null &&
  (r.selector === ":root[data-scheme='dark']" || r.selector === ':root[data-scheme="dark"]');

const isMediaDarkFallbackRoot = (r: Rule) =>
  r.media === DARK && r.selector === ':root:not([data-scheme])';

const inScheme = (r: Rule, scheme: Scheme) =>
  r.media === null || (scheme === 'dark' && r.media === DARK);

/** The stylesheet's default custom properties `.notebook-page` sees (`ganymede`). */
function stylesheetVariables(scheme: Scheme): Map<string, string> {
  const vars = new Map<string, string>();
  const take = (rules: Rule[], match: (r: Rule) => boolean) => {
    for (const r of rules) {
      if (!match(r)) continue;
      for (const [k, v] of r.decls) if (k.startsWith('--')) vars.set(k, v);
    }
  };
  take(app, r => r.media === null && r.selector === ':root');
  if (scheme === 'dark') {
    take(app, isDarkSchemeRoot);
  }
  const orderedJupyter = [
    ...jupyter.filter(r => r.media === null),
    ...jupyter.filter(r => r.media !== null),
  ];
  take(orderedJupyter, r => r.selector === '.notebook-page' && inScheme(r, scheme));
  return vars;
}

/** The custom properties `.notebook-page` sees for a catalog theme and scheme. */
function variables(scheme: Scheme, theme?: CatalogTheme): Map<string, string> {
  const vars = stylesheetVariables(scheme);
  if (theme) {
    for (const [cssVar, value] of Object.entries(themePageVariables(theme.id, scheme))) {
      vars.set(cssVar, value);
    }
  }
  return vars;
}

function resolve(value: string, vars: Map<string, string>): string {
  for (let n = 0; n < 20; n++) {
    const m = /^var\((--[\w-]+)\s*(?:,\s*(.+))?\)$/.exec(value.trim());
    if (!m) return value.trim();
    const next = vars.get(m[1]!) ?? m[2];
    if (next === undefined) throw new Error(`undefined ${m[1]}`);
    value = next;
  }
  throw new Error(`var() loop at ${value}`);
}

type RGBA = [number, number, number, number];

function color(value: string): RGBA {
  const hex = /^#([0-9a-f]{3}|[0-9a-f]{6})$/i.exec(value);
  if (hex) {
    const h = hex[1]!.length === 3 ? [...hex[1]!].map(c => c + c).join('') : hex[1]!;
    return [0, 2, 4].map(k => parseInt(h.slice(k, k + 2), 16)).concat(1) as RGBA;
  }
  const fn = /^rgba?\(([^)]+)\)$/.exec(value);
  if (fn) {
    const [r, g, b, a = '1'] = fn[1]!.split(/[\s,/]+/).filter(Boolean);
    return [Number(r), Number(g), Number(b), Number(a)];
  }
  if (value === 'white') return [255, 255, 255, 1];
  throw new Error(`unparsed color ${value}`);
}

/** `fg` at `alpha` (its own alpha times any opacity) over an opaque `bg`. */
function over(fg: RGBA, bg: RGBA, opacity = 1): RGBA {
  const a = fg[3] * opacity;
  return [0, 1, 2].map(k => fg[k]! * a + bg[k]! * (1 - a)).concat(1) as RGBA;
}

function luminance([r, g, b]: RGBA): number {
  const lin = (v: number) => {
    v /= 255;
    return v <= 0.03928 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4;
  };
  return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b);
}

function contrast(a: RGBA, b: RGBA): number {
  const [hi, lo] = [luminance(a), luminance(b)].sort((x, y) => y - x);
  return (hi + 0.05) / (lo + 0.05);
}

/** A rule's declaration in a scheme, the dark block overriding. */
function decl(rules: Rule[], selector: string, prop: string, scheme: Scheme): string | undefined {
  let value: string | undefined;
  for (const r of rules) {
    if (r.selector === selector && r.media === null && r.decls.has(prop)) value = r.decls.get(prop);
  }
  if (scheme === 'dark') {
    for (const r of rules) {
      if (r.selector === selector && r.media === DARK && r.decls.has(prop)) {
        value = r.decls.get(prop);
      }
    }
  }
  return value;
}

const opacity = (v: string | undefined, vars: Map<string, string>) =>
  v === undefined ? 1 : Number(resolve(v, vars));

function expectSameColor(actual: RGBA, expected: RGBA, label: string): void {
  expect(actual[0], `${label} red`).toBeCloseTo(expected[0], 1);
  expect(actual[1], `${label} green`).toBeCloseTo(expected[1], 1);
  expect(actual[2], `${label} blue`).toBeCloseTo(expected[2], 1);
  expect(actual[3], `${label} alpha`).toBeCloseTo(expected[3], 3);
}

describe('text contrast (#799, #856)', () => {
  // Every rule that puts --on-accent text on an accent fill: the primary
  // buttons, notice actions, highlighted menu and palette rows, the
  // keyboard bar's primary key, the journal's follow button.
  const fillOf = (r: Rule) => r.decls.get('background') ?? r.decls.get('background-color');
  const filled = [...app, ...jupyter].filter(
    r => r.decls.get('color') === 'var(--on-accent)' && /^var\(--accent/.test(fillOf(r) ?? ''),
  );
  // White text on an accent fill, which --on-accent replaced (#845): the
  // accent is the icon's orange now, too light for white.
  const WHITE = /^(#fff|#ffffff|white)$/i;
  const whiteOnAccent = [...app, ...jupyter].filter(
    r => WHITE.test(r.decls.get('color') ?? '') && /^var\(--accent/.test(fillOf(r) ?? ''),
  );

  // The accent as text color. Plain --accent is for icons only (the
  // sources list's tint, a selected choice's icon), where 3:1 is enough;
  // text takes --accent-text.
  const accentText = [...app, ...jupyter].filter(r =>
    /^var\(--accent(-text)?\)$/.test(r.decls.get('color') ?? ''),
  );
  const ICONS = ['.source-item .tint', '.choice.selected svg'];

  // Rules whose fill is a parent's, not their own (#845 review): the Run
  // button and its menu sit on .run-group's fill, the palette's shortcut
  // keys on an active row's. Filtering the rules' own backgrounds misses
  // them, so the pairs are named here and both ends are checked.
  const FILLED_BY_PARENT: [child: string, parent: string][] = [
    ['.run-button', '.run-group'],
    ['.run-menu-button', '.run-group'],
    ['.palette-item.active .palette-keys', '.palette-item.active'],
  ];
  const backgroundOf = (selector: string, scheme: Scheme) =>
    decl([...app, ...jupyter], selector, 'background', scheme) ??
    decl([...app, ...jupyter], selector, 'background-color', scheme);

  it('uses plain --accent as a text color only on icons', () => {
    const plain = accentText
      .filter(r => r.decls.get('color') === 'var(--accent)')
      .map(r => r.selector);
    expect(plain.sort()).toEqual([...ICONS].sort());
    const text = accentText.map(r => r.selector);
    for (const s of [
      '.pane-notice-dismiss',
      '.journal-running',
      '.title-eyebrow',
      '.page-eyebrow',
      '.journal-eyebrow',
      '.notebook-page .cm-md-live .cm-md-link',
      '.touch-ui .notebook-page .gn-add-button',
    ]) {
      expect(text).toContain(s);
    }
  });

  it('finds the filled accent rules, the primary button among them', () => {
    expect(filled.map(r => r.selector)).toContain('.push-button.primary');
    expect(filled.length).toBeGreaterThanOrEqual(7);
  });

  it('puts no white text on an accent fill any more (#845)', () => {
    expect(whiteOnAccent.map(r => r.selector)).toEqual([]);
    // The rules that read a parent's fill, which the filter above misses.
    for (const [child, parent] of FILLED_BY_PARENT) {
      for (const scheme of schemes) {
        expect(backgroundOf(parent, scheme), `${parent} in ${scheme}`).toMatch(/^var\(--accent/);
        const text = decl([...app, ...jupyter], child, 'color', scheme);
        expect(text, `${child} in ${scheme}`).toBeDefined();
        expect(WHITE.test(text!), `${child} in ${scheme}`).toBe(false);
      }
    }
  });

  it('keeps the stylesheet defaults in lockstep with catalog.json ganymede and zero-JS dark fallback (#856)', () => {
    const darkAttrRule = app.find(isDarkSchemeRoot);
    const darkMediaRule = app.find(isMediaDarkFallbackRoot);
    expect(darkAttrRule).toBeDefined();
    expect(darkMediaRule).toBeDefined();
    const darkAttrVars = [...darkAttrRule!.decls].filter(([k]) => k.startsWith('--'));
    const darkMediaVars = [...darkMediaRule!.decls].filter(([k]) => k.startsWith('--'));
    expect(darkMediaVars).toEqual(darkAttrVars);

    const ganymede = catalogTheme(DEFAULT_THEME_ID)!;
    expect(ganymede).toBeDefined();
    for (const scheme of schemes) {
      const cssVars = stylesheetVariables(scheme);
      const catalogVars = themePageVariables(ganymede.id, scheme);
      for (const [, cssVar] of PAGE_TOKEN_CSS_VARS) {
        const cssResolved = resolve(cssVars.get(cssVar)!, cssVars);
        expect(cssResolved, `ganymede ${scheme} ${cssVar}`).toBe(catalogVars[cssVar]);
      }
    }
  });

  for (const theme of THEMES) {
    describe(`theme ${theme.id}`, () => {
      for (const scheme of schemes) {
        it(`the accent as an indicator reads at 3:1 on the page and sidebar in ${scheme}`, () => {
          // Focus rings, the drop line, the active-cell bar and the sidebar's
          // source tint are non-text: 3:1, not 4.5:1 (#845 review).
          const vars = variables(scheme, theme);
          const accent = color(resolve('var(--accent)', vars));
          for (const bg of ['var(--window-bg)', 'var(--sidebar-solid)', 'var(--cell-bg)']) {
            const ratio = contrast(accent, color(resolve(bg, vars)));
            expect(ratio, `${theme.id} ${scheme} ${bg} ${ratio.toFixed(2)}`).toBeGreaterThanOrEqual(
              3,
            );
          }
        });

        it(`text on a parent's accent fill reads at ${AA}:1 in ${scheme}`, () => {
          const vars = variables(scheme, theme);
          for (const [child, parent] of FILLED_BY_PARENT) {
            const fill = color(resolve(backgroundOf(parent, scheme)!, vars));
            expect(fill[3], parent).toBe(1);
            const text = color(resolve(decl([...app, ...jupyter], child, 'color', scheme)!, vars));
            const opacityOf = opacity(decl([...app, ...jupyter], child, 'opacity', scheme), vars);
            const shown = over(text, fill, opacityOf);
            const ratio = contrast(shown, fill);
            expect(
              ratio,
              `${theme.id} ${scheme} ${child} ${ratio.toFixed(2)}`,
            ).toBeGreaterThanOrEqual(AA);
          }
        });

        it(`--on-accent on every accent fill reads at ${AA}:1 in ${scheme}`, () => {
          const vars = variables(scheme, theme);
          const text = color(resolve('var(--on-accent)', vars));
          for (const r of filled) {
            const bg = color(resolve(fillOf(r)!, vars));
            expect(bg[3], r.selector).toBe(1);
            const ratio = contrast(text, bg);
            expect(
              ratio,
              `${theme.id} ${scheme} ${r.selector} ${ratio.toFixed(2)}`,
            ).toBeGreaterThanOrEqual(AA);
          }
        });

        it(`the accent as text reads at ${AA}:1 in ${scheme}`, () => {
          const vars = variables(scheme, theme);
          const page = color(resolve('var(--window-bg)', vars));
          const cell = over(color(resolve('var(--cell-bg)', vars)), page);
          for (const r of accentText) {
            if (ICONS.includes(r.selector)) continue;
            const own = fillOf(r);
            const bg = own ? over(color(resolve(own, vars)), page) : page;
            // The text color as this scheme draws it: a dark-only override counts.
            const text = color(
              resolve(decl([...app, ...jupyter], r.selector, 'color', scheme)!, vars),
            );
            const ratio = contrast(over(text, bg), bg);
            expect(
              ratio,
              `${theme.id} ${scheme} ${r.selector} ${ratio.toFixed(2)}`,
            ).toBeGreaterThanOrEqual(AA);
          }
          // Links: rendered Markdown on the page, live Markdown on a cell.
          for (const bg of [page, cell]) {
            for (const v of ['var(--jp-content-link-color)', 'var(--accent-text)']) {
              const ratio = contrast(over(color(resolve(v, vars)), bg), bg);
              expect(
                ratio,
                `${theme.id} ${scheme} ${v} ${ratio.toFixed(2)}`,
              ).toBeGreaterThanOrEqual(AA);
            }
          }
          // Toolbar eyebrow sits on translucent --toolbar-bg over --window-bg (#897).
          const bar = over(color(resolve('var(--toolbar-bg)', vars)), page);
          const eyebrow = color(resolve(decl(app, '.title-eyebrow', 'color', scheme)!, vars));
          const eyebrowRatio = contrast(over(eyebrow, bar), bar);
          expect(
            eyebrowRatio,
            `${theme.id} ${scheme} .title-eyebrow on toolbar ${eyebrowRatio.toFixed(2)}`,
          ).toBeGreaterThanOrEqual(AA);
        });

        it(`execution prompts read at ${AA}:1 in ${scheme}, active, inactive or selected`, () => {
          const vars = variables(scheme, theme);
          const page = color(resolve('var(--window-bg)', vars));
          // JupyterLab fills selected cells with this in command mode.
          const selected = over(
            color(resolve('var(--jp-notebook-multiselected-color)', vars)),
            page,
          );
          const prompts = ['.notebook-page .jp-InputPrompt', '.notebook-page .jp-OutputPrompt'];
          for (const [bg, selector] of [page, selected].flatMap(bg =>
            prompts.map(s => [bg, s] as const),
          )) {
            const own = opacity(decl(jupyter, selector, 'opacity', scheme), vars);
            const cases = [
              ['--jp-cell-inprompt-font-color', '--jp-cell-prompt-opacity'],
              ['--jp-cell-outprompt-font-color', '--jp-cell-prompt-opacity'],
              ['--jp-cell-prompt-not-active-font-color', '--jp-cell-prompt-not-active-opacity'],
            ];
            for (const [fg, alpha] of cases) {
              // JupyterLab's own values if the shell stopped setting them
              // would fail here: they are not in `vars`.
              const text = color(resolve(`var(${fg})`, vars));
              const ratio = contrast(over(text, bg, own * opacity(`var(${alpha})`, vars)), bg);
              expect(
                ratio,
                `${theme.id} ${scheme} ${selector} ${fg} ${ratio.toFixed(2)}`,
              ).toBeGreaterThanOrEqual(AA);
            }
          }
        });

        it(`the insert buttons' text reads at ${AA}:1 in ${scheme}, while quiet`, () => {
          const vars = variables(scheme, theme);
          const page = color(resolve('var(--window-bg)', vars));
          const button = '.touch-ui .notebook-page .gn-add-button';
          const quiet = opacity(
            decl(jupyter, '.touch-ui .notebook-page .gn-add-cell', 'opacity', scheme),
            vars,
          );
          const fill = over(
            color(resolve(decl(jupyter, button, 'background', scheme)!, vars)),
            page,
          );
          const text = color(resolve(decl(jupyter, button, 'color', scheme)!, vars));
          // The row's opacity fades the button's fill and its text together.
          const shownFill = over(fill, page, quiet);
          const shownText = over(over(text, fill), page, quiet);
          const ratio = contrast(shownText, shownFill);
          expect(ratio, `${theme.id} ${scheme} ${ratio.toFixed(2)}`).toBeGreaterThanOrEqual(AA);
        });
      }
    });
  }

  // Text on the orange fill: the machine banner (#802), and any later
  // rule that sets a text color over var(--orange).
  const onOrange = [...app, ...jupyter].filter(
    r => fillOf(r) === 'var(--orange)' && r.decls.has('color'),
  );

  it('finds the text on an orange fill, the machine banner among it', () => {
    expect(onOrange.map(r => r.selector)).toContain('.machine-banner');
  });

  for (const theme of THEMES) {
    for (const scheme of schemes) {
      it(`text on the orange fill reads at ${AA}:1 for ${theme.id} in ${scheme} (#802)`, () => {
        const vars = variables(scheme, theme);
        for (const r of onOrange) {
          const bg = color(resolve(fillOf(r)!, vars));
          expect(bg[3], r.selector).toBe(1);
          const text = color(
            resolve(decl([...app, ...jupyter], r.selector, 'color', scheme)!, vars),
          );
          const ratio = contrast(over(text, bg), bg);
          expect(
            ratio,
            `${theme.id} ${scheme} ${r.selector} ${ratio.toFixed(2)}`,
          ).toBeGreaterThanOrEqual(AA);
        }
      });
    }
  }

  it('fails the colors the issue measured', () => {
    // The checks above can fail: the old values, through the same math.
    const white = color('#fff');
    expect(contrast(white, color('#007aff'))).toBeLessThan(AA);
    expect(contrast(white, color('#0a84ff'))).toBeLessThan(AA);
    const light = color('#ffffff');
    expect(contrast(over(color('#616161'), light, 0.5), light)).toBeLessThan(AA);
    expect(contrast(color('#007aff'), light)).toBeLessThan(AA);
    const soft = over(color('rgba(0, 122, 255, 0.12)'), light);
    expect(contrast(over(color('rgba(60, 60, 67, 0.72)'), soft), soft)).toBeLessThan(AA);
    const dark = color('#1e1e20');
    expect(contrast(over(color('#0a84ff'), dark, 0.55), dark)).toBeLessThan(AA);
    // #802: white on the orange, light and dark.
    expect(contrast(white, color('#ff9500'))).toBeLessThan(AA);
    expect(contrast(white, color('#ff9f0a'))).toBeLessThan(AA);
  });
});

describe('secondary metadata text and native palettes (#814, #856)', () => {
  // The status line in the toolbar (Toolbar.tsx), a cell's meta line
  // (cell-controls.ts), the meta line under a cell's outputs and the run
  // gutter's count and time (#852): --meta-color, as strong as the prompts
  // (#799).
  const status = '.status-line';
  const metaLines = [
    '.touch-ui .notebook-page .gn-cell-meta',
    '.notebook-page .gn-output-meta',
    ':root:not(.touch-ui) .notebook-page .gn-cell-gutter',
  ];

  for (const theme of THEMES) {
    describe(`theme ${theme.id}`, () => {
      for (const scheme of schemes) {
        it(`the status line reads at ${AA}:1 in ${scheme}, still and on hover`, () => {
          const vars = variables(scheme, theme);
          const page = color(resolve('var(--window-bg)', vars));
          const bar = over(color(resolve('var(--toolbar-bg)', vars)), page);
          const text = color(resolve(decl(app, status, 'color', scheme)!, vars));
          const ratio = contrast(over(text, bar), bar);
          expect(ratio, `${theme.id} ${scheme} ${ratio.toFixed(2)}`).toBeGreaterThanOrEqual(AA);
          // The toolbar is translucent, and the line's hover fill sits on it.
          const hover = over(
            color(resolve(decl(app, '.status-line:hover', 'background', scheme)!, vars)),
            bar,
          );
          const onHover = contrast(over(text, hover), hover);
          expect(onHover, `${theme.id} ${scheme} ${onHover.toFixed(2)}`).toBeGreaterThanOrEqual(AA);
        });

        it(`the cell’s meta text reads at ${AA}:1 in ${scheme}, on the card and selected`, () => {
          const vars = variables(scheme, theme);
          const page = color(resolve('var(--window-bg)', vars));
          // A cell is a card now (#852); a selected one still takes JupyterLab's
          // multiselect fill, which a multiselect of one draws too.
          const card = over(color(resolve('var(--cell-bg)', vars)), page);
          const selected = over(
            color(resolve('var(--jp-notebook-multiselected-color)', vars)),
            card,
          );
          const outputWell = over(color(resolve('var(--cell-output-bg)', vars)), page);
          for (const selector of metaLines) {
            const text = color(resolve(decl(jupyter, selector, 'color', scheme)!, vars));
            const surfaces =
              selector === '.notebook-page .gn-output-meta'
                ? [card, selected, outputWell]
                : [card, selected];
            for (const bg of surfaces) {
              const ratio = contrast(over(text, bg), bg);
              expect(
                ratio,
                `${theme.id} ${scheme} ${selector} ${ratio.toFixed(2)}`,
              ).toBeGreaterThanOrEqual(AA);
            }
          }
        });

        it(`the recessed output well is distinct from the cell card and reads at ${AA}:1 in ${scheme} (#960)`, () => {
          const vars = variables(scheme, theme);
          const page = color(resolve('var(--window-bg)', vars));
          const card = over(color(resolve('var(--cell-bg)', vars)), page);
          const well = over(color(resolve('var(--cell-output-bg)', vars)), page);
          expect(well).not.toEqual(card);
          const errorSurface = over(
            color(resolve('var(--jp-rendermime-error-background)', vars)),
            well,
          );
          for (const [label, fgVar, bg] of [
            ['--text on output well', 'var(--text)', well],
            ['--meta-color on output well', 'var(--meta-color)', well],
            ['--accent-text on output well', 'var(--accent-text)', well],
            ['--text on error bar in output well', 'var(--text)', errorSurface],
          ] as const) {
            const fg = color(resolve(fgVar, vars));
            const ratio = contrast(over(fg, bg), bg);
            expect(
              ratio,
              `${theme.id} ${scheme} ${label} ${ratio.toFixed(2)}`,
            ).toBeGreaterThanOrEqual(AA);
          }
        });

        it(`headings use the theme heading token and read at ${AA}:1 in ${scheme} (#897, #856)`, () => {
          const vars = variables(scheme, theme);
          const page = color(resolve('var(--window-bg)', vars));
          const cell = over(color(resolve('var(--cell-bg)', vars)), page);
          const expectedHex = theme[scheme].page.heading;
          const heading = color(resolve('var(--heading)', vars));
          expect(heading).toEqual(color(expectedHex));
          if (theme.id === DEFAULT_THEME_ID) {
            expect(expectedHex).toBe(scheme === 'dark' ? '#f4e9d8' : '#1d1d1f');
          }
          for (const [rules, selector] of [
            [app, '.journal-title'],
            [app, '.journal-rendered .jp-RenderedMarkdown h1'],
            [jupyter, '.notebook-page .jp-MarkdownOutput h1'],
            [jupyter, '.notebook-page .jp-MarkdownOutput h2'],
            [jupyter, '.notebook-page .jp-MarkdownOutput h3'],
            [jupyter, '.notebook-page .cm-md-live .cm-md-h'],
          ] as const) {
            const value = decl(rules, selector, 'color', scheme);
            expect(value, `${selector} in ${scheme}`).toBe('var(--heading)');
            const fg = color(resolve(value!, vars));
            for (const bg of [page, cell]) {
              const ratio = contrast(over(fg, bg), bg);
              expect(
                ratio,
                `${theme.id} ${scheme} ${selector} ${ratio.toFixed(2)}`,
              ).toBeGreaterThanOrEqual(AA);
            }
          }
        });

        it(`native chrome tokens meet WCAG AA/AAA contrast in ${scheme} (#856)`, () => {
          const p = theme[scheme].page;
          const c = theme[scheme].chrome;
          const win = color(p.windowBg);
          const tint = color(c.sidebarTint);
          expect(tint[3], `${theme.id} ${scheme} sidebarTint alpha`).toBeGreaterThan(0);
          expect(tint[3], `${theme.id} ${scheme} sidebarTint alpha`).toBeLessThan(1);

          // Toolbar & status bar
          expect(contrast(color(p.onAccent), color(p.accentFill))).toBeGreaterThanOrEqual(AA);
          expect(contrast(color(c.titleText), win)).toBeGreaterThanOrEqual(AA);
          expect(contrast(over(color(c.statusBarText), win), win)).toBeGreaterThanOrEqual(AA);

          // Sidebar glass captions & brand/ink AAA
          const caption = color(c.sidebarCaption);
          const ink = color(c.sidebarInk);
          const brand = color(c.sidebarBrand);
          if (scheme === 'light') {
            const backdrops: [string, RGBA][] = [
              ['white', color('#ffffff')],
              ['windowBg', win],
              ['system light glass', color('#ececee')],
              ['mid-grey', color('#808080')],
              ['dark desktop', color('#1e1e1e')],
            ];
            for (const [label, backdrop] of backdrops) {
              const bg = over(tint, backdrop);
              expect(
                contrast(caption, bg),
                `${theme.id} light caption over ${label}`,
              ).toBeGreaterThanOrEqual(AA);
            }
            const defaultSurface = over(tint, color('#ececee'));
            expect(contrast(ink, defaultSurface)).toBeGreaterThanOrEqual(AAA);
            expect(contrast(brand, defaultSurface)).toBeGreaterThanOrEqual(AAA);
          } else {
            const backdrops: [string, RGBA][] = [
              ['windowBg', win],
              ['system dark glass', color('#28282a')],
              ['black', color('#000000')],
            ];
            for (const [label, backdrop] of backdrops) {
              const bg = over(tint, backdrop);
              expect(
                contrast(caption, bg),
                `${theme.id} dark caption over ${label}`,
              ).toBeGreaterThanOrEqual(AA);
            }
            const defaultSurface = over(tint, win);
            expect(contrast(brand, defaultSurface)).toBeGreaterThanOrEqual(AAA);
            expect(contrast(ink, defaultSurface)).toBeGreaterThanOrEqual(AAA);
          }

          // iPad inline outline highlight
          const ipadSurface = over(tint, win);
          expect(contrast(color(c.ipadCurrentOutline), ipadSurface)).toBeGreaterThanOrEqual(AA);

          // iPhone header gradient endpoints
          for (const endpoint of [color(c.phoneHeaderLeading), color(c.phoneHeaderTrailing)]) {
            expect(contrast(color(c.phoneHeaderTitle), endpoint)).toBeGreaterThanOrEqual(AA);
            expect(contrast(color(c.phoneHeaderSubtitle), endpoint)).toBeGreaterThanOrEqual(AA);
          }
          expect(contrast(caption, win)).toBeGreaterThanOrEqual(AA);
        });
      }
    });
  }

  /*
   * The Mac and iOS asset-catalog colours (#892, #913) stay as compile-time
   * fallbacks for the default `ganymede` theme. Verify exact parity between
   * `Assets.xcassets/*.colorset` and `catalog.json["ganymede"]`, plus AA
   * contrast on every colorset pair.
   */
  type ColorSet = {
    colors?: {
      appearances?: { appearance: string; value: string }[];
      color?: { components?: Record<string, string> };
    }[];
  };
  function colorset(name: string, scheme: Scheme, platform: 'macOS' | 'iOS' = 'macOS'): RGBA {
    const file = new URL(
      `../apple/Resources/${platform}/Assets.xcassets/${name}.colorset/Contents.json`,
      // Vitest runs from the repository root, and `import.meta.url` is not
      // the file's place under its jsdom environment.
      `file://${process.cwd()}/`,
    );
    const entries = (JSON.parse(readFileSync(file, 'utf8')) as ColorSet).colors ?? [];
    const dark = entries.find(e =>
      e.appearances?.some(a => a.appearance === 'luminosity' && a.value === 'dark'),
    );
    const light = entries.find(e => !e.appearances?.length);
    const pick = (scheme === 'dark' ? dark : light) ?? light;
    const c = pick?.color?.components;
    if (!c) throw new Error(`no ${scheme} colour in ${name}.colorset`);
    // Asset catalogs write a component three ways: "0.5" (0–1), "0xF9"
    // (0–255 hexadecimal, as Xcode 15 writes them) and "128" (0–255
    // decimal). Read all three, and refuse anything above 255 rather than
    // quietly comparing a wrong colour. A decimal with a point is 0–1
    // ("1.000" is full); one without is 0–255 ("1" is nearly black).
    const component = (key: string) => {
      const raw = c[key];
      if (raw === undefined) throw new Error(`no ${key} in ${name}.colorset's ${scheme} colour`);
      const value = raw.trim();
      const hex = /^0x([0-9a-f]+)$/i.exec(value);
      const n = hex ? parseInt(hex[1]!, 16) : Number(value);
      if (!Number.isFinite(n) || n < 0) throw new Error(`${name}.colorset's ${key} isn't a number`);
      if (n > 255) throw new Error(`${name}.colorset's ${key} is above 255: ${value}`);
      if (hex || !value.includes('.')) return n;
      return n > 1 ? n : n * 255;
    };
    const alpha = c.alpha !== undefined ? Number(c.alpha) : 1;
    return [component('red'), component('green'), component('blue'), alpha];
  }

  for (const scheme of schemes) {
    it(`the Mac and iOS coloursets match catalog.json ganymede and read at ${AA}:1 in ${scheme} (#892, #913, #856)`, () => {
      const pairs: [fg: string, bg: string][] = [
        ['OnAccent', 'AccentFill'],
        ['TitleText', 'WindowBackground'],
      ];
      for (const platform of ['macOS', 'iOS'] as const) {
        for (const [fg, bg] of pairs) {
          const ratio = contrast(colorset(fg, scheme, platform), colorset(bg, scheme, platform));
          expect(ratio, `${platform} ${fg} on ${bg} ${ratio.toFixed(2)}`).toBeGreaterThanOrEqual(
            AA,
          );
        }
      }
      const ganymede = catalogTheme(DEFAULT_THEME_ID)![scheme];
      const sharedCatalogMap: [string, string][] = [
        ['AccentColor', ganymede.chrome.accentColor],
        ['AccentFill', ganymede.page.accentFill],
        ['OnAccent', ganymede.page.onAccent],
        ['Ready', ganymede.page.ready],
        ['SidebarTint', ganymede.chrome.sidebarTint],
        ['TitleText', ganymede.chrome.titleText],
        ['WindowBackground', ganymede.page.windowBg],
      ];
      for (const [name, expected] of sharedCatalogMap) {
        expectSameColor(
          colorset(name, scheme, 'macOS'),
          color(expected),
          `macOS ${name} ${scheme}`,
        );
        expectSameColor(colorset(name, scheme, 'iOS'), color(expected), `iOS ${name} ${scheme}`);
        expect(colorset(name, scheme, 'iOS')).toEqual(colorset(name, scheme, 'macOS'));
      }
      expectSameColor(
        colorset('StatusBarText', scheme, 'macOS'),
        color(ganymede.chrome.statusBarText),
        `macOS StatusBarText ${scheme}`,
      );
    });
  }

  for (const theme of THEMES) {
    for (const scheme of schemes) {
      it(`the non-live editing notice and its dismiss button read at ${AA}:1 in ${theme.id} ${scheme}, still and on hover (#706, #856)`, () => {
        const vars = variables(scheme, theme);
        const page = color(resolve('var(--window-bg)', vars));
        const surface = over(
          color(resolve(decl(app, '.nonlive-notice', 'background', scheme)!, vars)),
          page,
        );
        const text = color(resolve(decl(app, '.nonlive-notice', 'color', scheme)!, vars));
        expect(contrast(over(text, surface), surface)).toBeGreaterThanOrEqual(AA);

        const codeBg = over(
          color(resolve(decl(app, '.nonlive-notice code', 'background', scheme)!, vars)),
          surface,
        );
        const codeFg = color(resolve(decl(app, '.nonlive-notice code', 'color', scheme)!, vars));
        expect(contrast(over(codeFg, codeBg), codeBg)).toBeGreaterThanOrEqual(AA);

        const dismiss = color(
          resolve(decl(app, '.nonlive-notice-dismiss', 'color', scheme)!, vars),
        );
        expect(contrast(over(dismiss, surface), surface)).toBeGreaterThanOrEqual(AA);

        const dismissHover = over(
          color(resolve(decl(app, '.nonlive-notice-dismiss:hover', 'background', scheme)!, vars)),
          surface,
        );
        expect(contrast(over(dismiss, dismissHover), dismissHover)).toBeGreaterThanOrEqual(AA);
      });
    }
  }
});

describe('device dialogs (#568, #856)', () => {
  for (const theme of THEMES) {
    for (const scheme of schemes) {
      it(`destructive button, destructive action-sheet option, and asker text read at ${AA}:1 in ${theme.id} ${scheme}`, () => {
        const vars = variables(scheme, theme);
        const page = color(resolve('var(--window-bg)', vars));
        const sheet = over(color(resolve('var(--sheet-bg)', vars)), page);

        // Destructive primary push button (.push-button.destructive).
        const btnBg = color(
          resolve(decl(app, '.push-button.destructive', 'background', scheme)!, vars),
        );
        const btnFg = color(resolve(decl(app, '.push-button.destructive', 'color', scheme)!, vars));
        expect(btnBg[3]).toBe(1);
        const btnRatio = contrast(over(btnFg, btnBg), btnBg);
        expect(
          btnRatio,
          `${theme.id} ${scheme} .push-button.destructive ${btnRatio.toFixed(2)}`,
        ).toBeGreaterThanOrEqual(AA);

        // Destructive actionSheet option on resting and hover backgrounds.
        const optionRest = over(
          color(resolve(decl(app, '.device-dialog-option', 'background', scheme)!, vars)),
          sheet,
        );
        const optionHover = over(
          color(resolve(decl(app, '.device-dialog-option:hover', 'background', scheme)!, vars)),
          sheet,
        );
        const optionFg = color(
          resolve(decl(app, '.device-dialog-option.destructive', 'color', scheme)!, vars),
        );
        for (const [label, bg] of [
          ['resting', optionRest],
          ['hover', optionHover],
        ] as const) {
          const ratio = contrast(over(optionFg, bg), bg);
          expect(
            ratio,
            `${theme.id} ${scheme} .device-dialog-option.destructive (${label}) ${ratio.toFixed(2)}`,
          ).toBeGreaterThanOrEqual(AA);
        }

        // Asker attribution text on the dialog sheet.
        const askerFg = color(resolve(decl(app, '.device-dialog-asker', 'color', scheme)!, vars));
        const askerRatio = contrast(over(askerFg, sheet), sheet);
        expect(
          askerRatio,
          `${theme.id} ${scheme} .device-dialog-asker ${askerRatio.toFixed(2)}`,
        ).toBeGreaterThanOrEqual(AA);
      });
    }
  }
});

describe('variables inspector (#1085)', () => {
  const toneSelectors = [
    '.variable-tone-string',
    '.variable-tone-number',
    '.variable-tone-boolean',
    '.variable-tone-null',
    '.variable-tone-function',
    '.variable-tone-container',
    '.variable-tone-plain',
  ];

  for (const theme of THEMES) {
    for (const scheme of schemes) {
      it(`value tones, badges, and breadcrumbs read at ${AA}:1 in ${theme.id} ${scheme}`, () => {
        const vars = variables(scheme, theme);
        const page = color(resolve('var(--window-bg)', vars));
        const rowHover = over(
          color(resolve(decl(app, '.variable-row:hover', 'background', scheme)!, vars)),
          page,
        );

        for (const selector of toneSelectors) {
          const fg = color(resolve(decl(app, selector, 'color', scheme)!, vars));
          for (const [label, bg] of [
            ['resting', page],
            ['hover', rowHover],
          ] as const) {
            const ratio = contrast(over(fg, bg), bg);
            expect(
              ratio,
              `${theme.id} ${scheme} ${selector} (${label}) ${ratio.toFixed(2)}`,
            ).toBeGreaterThanOrEqual(AA);
          }
        }

        const badgeBg = over(
          color(resolve(decl(app, '.variable-badge', 'background', scheme)!, vars)),
          page,
        );
        const badgeFg = color(resolve(decl(app, '.variable-badge', 'color', scheme)!, vars));
        expect(
          contrast(over(badgeFg, badgeBg), badgeBg),
          `${theme.id} ${scheme} .variable-badge`,
        ).toBeGreaterThanOrEqual(AA);

        const crumbBar = over(
          color(resolve(decl(app, '.inspector-breadcrumbs', 'background', scheme)!, vars)),
          page,
        );
        const crumbHover = over(
          color(resolve(decl(app, '.inspector-crumb:hover', 'background', scheme)!, vars)),
          crumbBar,
        );
        const crumbFg = color(resolve(decl(app, '.inspector-crumb', 'color', scheme)!, vars));
        for (const [label, bg] of [
          ['resting', crumbBar],
          ['hover', crumbHover],
        ] as const) {
          expect(
            contrast(over(crumbFg, bg), bg),
            `${theme.id} ${scheme} .inspector-crumb (${label})`,
          ).toBeGreaterThanOrEqual(AA);
        }

        const controlBg = over(color(resolve('var(--control-bg)', vars)), page);
        const evalRunBg = over(
          color(resolve(decl(app, '.inspector-eval-run', 'background', scheme)!, vars)),
          page,
        );
        const evalRunFg = color(resolve(decl(app, '.inspector-eval-run', 'color', scheme)!, vars));
        expect(
          contrast(over(evalRunFg, evalRunBg), evalRunBg),
          `${theme.id} ${scheme} .inspector-eval-run`,
        ).toBeGreaterThanOrEqual(AA);

        const fnActiveBg = over(
          color(resolve(decl(app, '.inspector-fn-toggle.is-active', 'background', scheme)!, vars)),
          page,
        );
        const fnActiveFg = color(
          resolve(decl(app, '.inspector-fn-toggle.is-active', 'color', scheme)!, vars),
        );
        expect(
          contrast(over(fnActiveFg, fnActiveBg), fnActiveBg),
          `${theme.id} ${scheme} .inspector-fn-toggle.is-active`,
        ).toBeGreaterThanOrEqual(AA);

        const linkHover = over(
          color(resolve(decl(app, '.inspector-link-btn:hover', 'background', scheme)!, vars)),
          page,
        );
        const linkFg = color(resolve(decl(app, '.inspector-link-btn', 'color', scheme)!, vars));
        for (const [label, bg] of [
          ['resting', page],
          ['hover', linkHover],
        ] as const) {
          expect(
            contrast(over(linkFg, bg), bg),
            `${theme.id} ${scheme} .inspector-link-btn (${label})`,
          ).toBeGreaterThanOrEqual(AA);
        }

        for (const [selector, bg] of [
          ['.inspector-filter-input', controlBg],
          ['.inspector-sort-select', controlBg],
          ['.inspector-fn-toggle', page],
          ['.inspector-tree-toggle', page],
          ['.inspector-fallback-note', controlBg],
          ['.inspector-section-label', page],
          ['.inspector-eval-error', page],
          ['.inspector-eval-hint', page],
          ['.inspector-eval-unsupported', controlBg],
        ] as const) {
          const fg = color(resolve(decl(app, selector, 'color', scheme)!, vars));
          expect(
            contrast(over(fg, bg), bg),
            `${theme.id} ${scheme} ${selector}`,
          ).toBeGreaterThanOrEqual(AA);
        }

        // Eval drawer tree sits on its own declared surface; every value tone (resting + hover) must pass AA.
        const drawerBg = over(
          color(resolve(decl(app, '.inspector-eval-drawer', 'background', scheme)!, vars)),
          page,
        );
        const drawerTreeBg = over(
          color(
            resolve(
              decl(app, '.inspector-eval-drawer .variables-tree', 'background', scheme)!,
              vars,
            ),
          ),
          drawerBg,
        );
        const drawerRowHover = over(
          color(resolve(decl(app, '.variable-row:hover', 'background', scheme)!, vars)),
          drawerTreeBg,
        );
        for (const selector of toneSelectors) {
          const fg = color(resolve(decl(app, selector, 'color', scheme)!, vars));
          for (const [label, bg] of [
            ['drawer resting', drawerTreeBg],
            ['drawer hover', drawerRowHover],
          ] as const) {
            expect(
              contrast(over(fg, bg), bg),
              `${theme.id} ${scheme} ${selector} (${label})`,
            ).toBeGreaterThanOrEqual(AA);
          }
        }

        // Eval drawer buttons, header/status text, and eval input must pass AA.
        const evalBtnBg = over(
          color(resolve(decl(app, '.inspector-eval-btn', 'background', scheme)!, vars)),
          drawerBg,
        );
        const evalBtnHover = over(
          color(
            resolve(
              decl(app, '.inspector-eval-btn:hover:not(:disabled)', 'background', scheme)!,
              vars,
            ),
          ),
          drawerBg,
        );
        const evalBtnFg = color(resolve(decl(app, '.inspector-eval-btn', 'color', scheme)!, vars));
        for (const [label, bg] of [
          ['resting', evalBtnBg],
          ['hover', evalBtnHover],
        ] as const) {
          expect(
            contrast(over(evalBtnFg, bg), bg),
            `${theme.id} ${scheme} .inspector-eval-btn (${label})`,
          ).toBeGreaterThanOrEqual(AA);
        }
        const evalInputBg = over(
          color(resolve(decl(app, '.inspector-eval-input', 'background', scheme)!, vars)),
          page,
        );
        const evalInputFg = color(
          resolve(decl(app, '.inspector-eval-input', 'color', scheme)!, vars),
        );
        expect(
          contrast(over(evalInputFg, evalInputBg), evalInputBg),
          `${theme.id} ${scheme} .inspector-eval-input`,
        ).toBeGreaterThanOrEqual(AA);
        for (const selector of [
          '.inspector-eval-drawer-title',
          '.inspector-eval-status',
        ] as const) {
          const fg = color(resolve(decl(app, selector, 'color', scheme)!, vars));
          expect(
            contrast(over(fg, drawerBg), drawerBg),
            `${theme.id} ${scheme} ${selector}`,
          ).toBeGreaterThanOrEqual(AA);
        }

        // Pinned and eval error cards: text >= 4.5:1 AA and 2px var(--red) left stripe >= 3:1 UI contrast.
        const redStripe = color(resolve('var(--red)', vars));
        for (const selector of ['.inspector-pinned-error', '.inspector-eval-error'] as const) {
          const cardBg = over(
            color(resolve(decl(app, selector, 'background', scheme)!, vars)),
            page,
          );
          const cardFg = color(resolve(decl(app, selector, 'color', scheme)!, vars));
          expect(
            contrast(over(cardFg, cardBg), cardBg),
            `${theme.id} ${scheme} ${selector} text`,
          ).toBeGreaterThanOrEqual(AA);
          expect(
            contrast(over(redStripe, cardBg), cardBg),
            `${theme.id} ${scheme} ${selector} border-left red`,
          ).toBeGreaterThanOrEqual(3);
        }

        // Breadcrumb expand button (.inspector-crumb-expand) on breadcrumb bar (resting + hover).
        const crumbExpandFg = color(
          resolve(decl(app, '.inspector-crumb-expand', 'color', scheme)!, vars),
        );
        const crumbExpandHoverBg = over(
          color(resolve(decl(app, '.inspector-crumb-expand:hover', 'background', scheme)!, vars)),
          crumbBar,
        );
        const crumbExpandHoverFg = color(
          resolve(decl(app, '.inspector-crumb-expand:hover', 'color', scheme)!, vars),
        );
        expect(
          contrast(over(crumbExpandFg, crumbBar), crumbBar),
          `${theme.id} ${scheme} .inspector-crumb-expand (resting)`,
        ).toBeGreaterThanOrEqual(AA);
        expect(
          contrast(over(crumbExpandHoverFg, crumbExpandHoverBg), crumbExpandHoverBg),
          `${theme.id} ${scheme} .inspector-crumb-expand (hover)`,
        ).toBeGreaterThanOrEqual(AA);

        // Expanded variable modal (#1105): header, view tabs, notice, error card, table, tree, raw.
        const modalHeaderBg = over(
          color(resolve(decl(app, '.expanded-header', 'background', scheme)!, vars)),
          page,
        );
        const modalTypeFg = color(
          resolve(decl(app, '.variable-modal-type', 'color', scheme)!, vars),
        );
        expect(
          contrast(over(modalTypeFg, modalHeaderBg), modalHeaderBg),
          `${theme.id} ${scheme} .variable-modal-type`,
        ).toBeGreaterThanOrEqual(AA);

        const viewsBg = over(
          color(resolve(decl(app, '.variable-modal-views', 'background', scheme)!, vars)),
          modalHeaderBg,
        );
        const viewBtnFg = color(
          resolve(decl(app, '.variable-modal-view-btn', 'color', scheme)!, vars),
        );
        const viewBtnHoverBg = over(
          color(
            resolve(
              decl(
                app,
                '.variable-modal-view-btn:hover:not(:disabled):not(.is-active)',
                'background',
                scheme,
              )!,
              vars,
            ),
          ),
          viewsBg,
        );
        for (const [label, bg] of [
          ['resting', viewsBg],
          ['hover', viewBtnHoverBg],
        ] as const) {
          expect(
            contrast(over(viewBtnFg, bg), bg),
            `${theme.id} ${scheme} .variable-modal-view-btn (${label})`,
          ).toBeGreaterThanOrEqual(AA);
        }
        const viewBtnActiveBg = over(
          color(
            resolve(decl(app, '.variable-modal-view-btn.is-active', 'background', scheme)!, vars),
          ),
          viewsBg,
        );
        const viewBtnActiveFg = color(
          resolve(decl(app, '.variable-modal-view-btn.is-active', 'color', scheme)!, vars),
        );
        expect(
          contrast(over(viewBtnActiveFg, viewBtnActiveBg), viewBtnActiveBg),
          `${theme.id} ${scheme} .variable-modal-view-btn.is-active`,
        ).toBeGreaterThanOrEqual(AA);

        const modalNoticeBg = over(
          color(resolve(decl(app, '.variable-modal-notice', 'background', scheme)!, vars)),
          page,
        );
        const modalNoticeFg = color(
          resolve(decl(app, '.variable-modal-notice', 'color', scheme)!, vars),
        );
        expect(
          contrast(over(modalNoticeFg, modalNoticeBg), modalNoticeBg),
          `${theme.id} ${scheme} .variable-modal-notice`,
        ).toBeGreaterThanOrEqual(AA);

        const modalErrorBg = over(
          color(resolve(decl(app, '.variable-modal-error', 'background', scheme)!, vars)),
          page,
        );
        const modalErrorFg = color(
          resolve(decl(app, '.variable-modal-error', 'color', scheme)!, vars),
        );
        expect(
          contrast(over(modalErrorFg, modalErrorBg), modalErrorBg),
          `${theme.id} ${scheme} .variable-modal-error text`,
        ).toBeGreaterThanOrEqual(AA);
        expect(
          contrast(over(redStripe, modalErrorBg), modalErrorBg),
          `${theme.id} ${scheme} .variable-modal-error border-left red`,
        ).toBeGreaterThanOrEqual(3);

        const tableBg = over(
          color(resolve(decl(app, '.variable-modal-table', 'background', scheme)!, vars)),
          page,
        );
        const tableHoverBg = over(
          color(
            resolve(decl(app, '.variable-modal-table tbody tr:hover', 'background', scheme)!, vars),
          ),
          tableBg,
        );
        for (const selector of toneSelectors) {
          const fg = color(resolve(decl(app, selector, 'color', scheme)!, vars));
          for (const [label, bg] of [
            ['modal table resting', tableBg],
            ['modal table hover', tableHoverBg],
          ] as const) {
            expect(
              contrast(over(fg, bg), bg),
              `${theme.id} ${scheme} ${selector} (${label})`,
            ).toBeGreaterThanOrEqual(AA);
          }
        }
        for (const selector of [
          '.variable-modal-cell-key',
          '.variable-modal-cell-key.is-index',
          '.variable-modal-cell-type',
          '.variable-modal-cell-value',
        ] as const) {
          const fg = color(resolve(decl(app, selector, 'color', scheme)!, vars));
          for (const [label, bg] of [
            ['resting', tableBg],
            ['hover', tableHoverBg],
          ] as const) {
            expect(
              contrast(over(fg, bg), bg),
              `${theme.id} ${scheme} ${selector} (${label})`,
            ).toBeGreaterThanOrEqual(AA);
          }
        }

        const thBgBase = color(
          resolve(decl(app, '.variable-modal-table thead th', 'background', scheme)!, vars),
        );
        expect(
          thBgBase[3],
          `${theme.id} ${scheme} .variable-modal-table thead th must be opaque`,
        ).toBe(1);
        const thBg = over(color(resolve('var(--control-bg)', vars)), thBgBase);
        const thFg = color(
          resolve(decl(app, '.variable-modal-table thead th', 'color', scheme)!, vars),
        );
        expect(
          contrast(over(thFg, thBg), thBg),
          `${theme.id} ${scheme} .variable-modal-table thead th`,
        ).toBeGreaterThanOrEqual(AA);
        const sortBtnFg = color(
          resolve(decl(app, '.variable-modal-sort-btn', 'color', scheme)!, vars),
        );
        const sortBtnHoverFg = color(
          resolve(decl(app, '.variable-modal-sort-btn:hover', 'color', scheme)!, vars),
        );
        expect(
          contrast(over(sortBtnFg, thBg), thBg),
          `${theme.id} ${scheme} .variable-modal-sort-btn`,
        ).toBeGreaterThanOrEqual(AA);
        expect(
          contrast(over(sortBtnHoverFg, thBg), thBg),
          `${theme.id} ${scheme} .variable-modal-sort-btn:hover`,
        ).toBeGreaterThanOrEqual(AA);

        const evalBtnPressedBg = color(
          resolve(
            decl(app, ".inspector-eval-btn[aria-pressed='true']", 'background', scheme)!,
            vars,
          ),
        );
        const evalBtnPressedFg = color(
          resolve(decl(app, ".inspector-eval-btn[aria-pressed='true']", 'color', scheme)!, vars),
        );
        expect(
          contrast(over(evalBtnPressedFg, evalBtnPressedBg), evalBtnPressedBg),
          `${theme.id} ${scheme} .inspector-eval-btn[aria-pressed='true']`,
        ).toBeGreaterThanOrEqual(AA);

        const rowBtnBg = over(
          color(resolve(decl(app, '.variable-modal-row-btn', 'background', scheme)!, vars)),
          tableBg,
        );
        const rowBtnHoverBg = over(
          color(
            resolve(
              decl(app, '.variable-modal-row-btn:hover:not(:disabled)', 'background', scheme)!,
              vars,
            ),
          ),
          tableBg,
        );
        const rowBtnFg = color(
          resolve(decl(app, '.variable-modal-row-btn', 'color', scheme)!, vars),
        );
        for (const [label, bg] of [
          ['resting', rowBtnBg],
          ['hover', rowBtnHoverBg],
        ] as const) {
          expect(
            contrast(over(rowBtnFg, bg), bg),
            `${theme.id} ${scheme} .variable-modal-row-btn (${label})`,
          ).toBeGreaterThanOrEqual(AA);
        }

        const rawBarBg = over(
          color(resolve(decl(app, '.variable-modal-raw-bar', 'background', scheme)!, vars)),
          page,
        );
        const rawKindFg = color(
          resolve(decl(app, '.variable-modal-raw-kind', 'color', scheme)!, vars),
        );
        expect(
          contrast(over(rawKindFg, rawBarBg), rawBarBg),
          `${theme.id} ${scheme} .variable-modal-raw-kind`,
        ).toBeGreaterThanOrEqual(AA);

        const rawPreBg = over(
          color(resolve(decl(app, '.variable-modal-raw-pre', 'background', scheme)!, vars)),
          page,
        );
        const rawPreFg = color(
          resolve(decl(app, '.variable-modal-raw-pre', 'color', scheme)!, vars),
        );
        expect(
          contrast(over(rawPreFg, rawPreBg), rawPreBg),
          `${theme.id} ${scheme} .variable-modal-raw-pre`,
        ).toBeGreaterThanOrEqual(AA);

        const emptyFg = color(resolve(decl(app, '.variable-modal-empty', 'color', scheme)!, vars));
        expect(
          contrast(over(emptyFg, page), page),
          `${theme.id} ${scheme} .variable-modal-empty`,
        ).toBeGreaterThanOrEqual(AA);
      });
    }
  }
});

describe('ANSI colors in the variable dialog Raw view (#1196)', () => {
  const NAMES = [
    'black',
    'red',
    'green',
    'yellow',
    'blue',
    'magenta',
    'cyan',
    'white',
    'bright-black',
    'bright-red',
    'bright-green',
    'bright-yellow',
    'bright-blue',
    'bright-magenta',
    'bright-cyan',
    'bright-white',
  ];

  /** The `--gn-ansi-*` tokens the Raw `<pre>` defines in a scheme (dark overrides light). */
  function ansiTokens(scheme: Scheme): Map<string, string> {
    const tokens = new Map<string, string>();
    const take = (match: (r: Rule) => boolean) => {
      for (const r of app) {
        if (!match(r)) continue;
        for (const [k, v] of r.decls) if (k.startsWith('--gn-ansi-')) tokens.set(k, v);
      }
    };
    take(r => r.media === null && r.selector === '.variable-modal-raw-pre');
    if (scheme === 'dark') {
      take(
        r => r.media === null && r.selector === ":root[data-scheme='dark'] .variable-modal-raw-pre",
      );
    }
    return tokens;
  }

  // The no-JS dark fallback sets the same tokens as data-scheme='dark'.
  function fallbackTokens(): Map<string, string> {
    const tokens = new Map<string, string>();
    for (const r of app) {
      if (r.media === DARK && r.selector === ':root:not([data-scheme]) .variable-modal-raw-pre') {
        for (const [k, v] of r.decls) tokens.set(k, v);
      }
    }
    return tokens;
  }

  it('defines all 16 tokens for light, dark and the zero-JS dark fallback', () => {
    for (const tokens of [ansiTokens('light'), ansiTokens('dark'), fallbackTokens()]) {
      for (const name of NAMES) expect(tokens.has(`--gn-ansi-${name}`), name).toBe(true);
    }
    expect(fallbackTokens()).toEqual(ansiTokens('dark'));
  });

  for (const theme of THEMES) {
    for (const scheme of schemes) {
      it(`reads at ${AA}:1 on the Raw pane in ${theme.id} ${scheme}`, () => {
        const vars = variables(scheme, theme);
        const page = color(resolve('var(--window-bg)', vars));
        const tokens = ansiTokens(scheme);
        for (const name of NAMES) {
          const fg = color(tokens.get(`--gn-ansi-${name}`)!);
          expect(
            contrast(fg, page),
            `${theme.id} ${scheme} --gn-ansi-${name}`,
          ).toBeGreaterThanOrEqual(AA);
        }
      });
    }
  }

  it('gives a basic-color background with no foreground a text color that reads on it', () => {
    const rule = (selector: string) => app.find(r => r.media === null && r.selector === selector);
    for (let n = 0; n < 16; n++) {
      const code = n < 8 ? 40 + n : 100 + n - 8;
      const [run] = parseAnsi(`\u001b[${code}mx`);
      const classes = ansiRunClass(run!)!.split(' ');
      const bgClass = classes.find(c => c.startsWith('gn-ansi-bg-'));
      const fgClass = classes.find(c => c === 'gn-ansi-on-light' || c === 'gn-ansi-on-dark');
      expect(bgClass, `index ${n} background`).toBe(`gn-ansi-bg-${n}`);
      expect(fgClass, `index ${n} text class`).toBeDefined();
      const bg = color(rule(`.${bgClass}`)!.decls.get('background-color')!);
      const fg = color(rule(`.${fgClass}`)!.decls.get('color')!);
      expect(contrast(fg, bg), `index ${n} (${fgClass})`).toBeGreaterThanOrEqual(AA);
    }
  });

  it('declares each style class the parser emits', () => {
    const rule = (selector: string) => app.find(r => r.media === null && r.selector === selector);
    const expected: Record<string, [string, (v: string) => boolean]> = {
      'gn-ansi-bold': ['font-weight', v => v === '700'],
      // Dim lowers the opacity or sets its own color.
      'gn-ansi-dim': ['opacity', v => Number(v) > 0 && Number(v) < 1],
      'gn-ansi-italic': ['font-style', v => v === 'italic'],
      'gn-ansi-underline': ['text-decoration', v => v === 'underline'],
    };
    const [run] = parseAnsi('\u001b[1;2;3;4mx');
    const emitted = ansiRunClass(run!)!.split(' ');
    expect(emitted).toEqual(Object.keys(expected));
    for (const [name, [property, ok]] of Object.entries(expected)) {
      const value = rule(`.${name}`)?.decls.get(property);
      expect(value, `.${name} ${property}`).toBeDefined();
      expect(ok(value!), `.${name} ${property}: ${value}`).toBe(true);
    }
  });
});
