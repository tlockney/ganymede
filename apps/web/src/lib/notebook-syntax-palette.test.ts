// Keeps the Apple agent code palette in step with the JupyterLab theme
// variables the web agent code blocks use (#1139). The Swift values are
// copied by hand; this test fails when a JupyterLab update changes one.
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { describe, expect, it } from 'vitest';

const root = process.cwd();
const swift = readFileSync(
  join(root, '../apple/Sources/Ganymede/AgentCodeHighlight.swift'),
  'utf8',
);
const jupyterCSS = readFileSync(join(root, 'src/styles/jupyter.css'), 'utf8');

/** The palette fields and the CSS variable each one copies. */
const FIELD_VARIABLES: Record<string, string> = {
  keyword: '--jp-mirror-editor-keyword-color',
  atom: '--jp-mirror-editor-atom-color',
  definition: '--jp-mirror-editor-def-color',
  variable: '--jp-mirror-editor-variable-color',
  variable2: '--jp-mirror-editor-variable-2-color',
  variable3: '--jp-mirror-editor-variable-3-color',
  builtin: '--jp-mirror-editor-builtin-color',
  property: '--jp-mirror-editor-property-color',
  punctuation: '--jp-mirror-editor-punctuation-color',
  bracket: '--jp-mirror-editor-bracket-color',
  operatorColor: '--jp-mirror-editor-operator-color',
  comment: '--jp-mirror-editor-comment-color',
  string: '--jp-mirror-editor-string-color',
  string2: '--jp-mirror-editor-string-2-color',
  tag: '--jp-mirror-editor-tag-color',
  attribute: '--jp-mirror-editor-attribute-color',
  header: '--jp-mirror-editor-header-color',
  link: '--jp-mirror-editor-link-color',
};

const NAMED_COLORS: Record<string, string> = {
  blue: '#0000ff',
  green: '#008000',
  red: '#ff0000',
};

function paletteBlock(name: 'light' | 'dark'): string {
  const start = swift.indexOf(`static func ${name}(editorNumber`);
  expect(start).toBeGreaterThan(-1);
  const end = swift.indexOf(name === 'light' ? 'static func dark(' : 'static func palette(', start);
  expect(end).toBeGreaterThan(start);
  return swift.slice(start, end);
}

function parsePalette(name: 'light' | 'dark'): Map<string, string> {
  const values = new Map<string, string>();
  for (const line of paletteBlock(name).split('\n')) {
    const match =
      /^\s*(\w+): color\("#([0-9a-fA-F]{6})"\),?\s*\/\/ (--jp-mirror-editor-[\w-]+)/.exec(line);
    if (match) values.set(match[1]!, `#${match[2]!.toLowerCase()}`);
  }
  return values;
}

function cssValue(file: string, variable: string): string {
  const css = readFileSync(
    join(root, 'node_modules/@jupyterlab', file, 'style/variables.css'),
    'utf8',
  );
  const match = new RegExp(`${variable}\\s*:\\s*([^;]+);`).exec(css);
  expect(match, `${variable} in ${file}`).not.toBeNull();
  const raw = match![1]!.trim();
  const sixDigit = /#([0-9a-fA-F]{6})\b/.exec(raw)?.[1];
  if (sixDigit) return `#${sixDigit.toLowerCase()}`;
  const threeDigit = /#([0-9a-fA-F]{3})\b/.exec(raw)?.[1];
  if (threeDigit) {
    return `#${[...threeDigit].map(char => char + char).join('')}`.toLowerCase();
  }
  const rgb = /rgb\(\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)\s*\)/.exec(raw);
  if (rgb) {
    return `#${rgb
      .slice(1, 4)
      .map(value => Number(value).toString(16).padStart(2, '0'))
      .join('')}`;
  }
  const named = NAMED_COLORS[raw.toLowerCase()];
  if (named) return named;
  throw new Error(`Unhandled CSS color for ${variable}: ${raw}`);
}

describe('Apple agent code palette', () => {
  it('has every field in both appearances', () => {
    const light = parsePalette('light');
    const dark = parsePalette('dark');
    expect([...light.keys()].sort()).toEqual(Object.keys(FIELD_VARIABLES).sort());
    expect([...dark.keys()].sort()).toEqual(Object.keys(FIELD_VARIABLES).sort());
  });

  it.each(Object.entries(FIELD_VARIABLES))(
    'copies %s from %s in both appearances',
    (field, variable) => {
      const light = parsePalette('light');
      const dark = parsePalette('dark');
      expect(light.get(field), `${field} light`).toBe(cssValue('theme-light-extension', variable));
      expect(dark.get(field), `${field} dark`).toBe(cssValue('theme-dark-extension', variable));
    },
  );

  it('takes numbers from the app theme, which agent Markdown also overrides', () => {
    expect(swift).toMatch(/number: editorNumber, \/\/ --jp-mirror-editor-number-color/);
    expect(jupyterCSS).toMatch(/\.agent-panel\s*\{\s*\n\s*--jp-mirror-editor-number-color/);
  });
});
