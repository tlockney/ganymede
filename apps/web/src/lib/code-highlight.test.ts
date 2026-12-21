import '../test/notebook-env';
import { jupyterHighlightStyle } from '@jupyterlab/codemirror';
import { describe, expect, it } from 'vitest';
import {
  MAX_HIGHLIGHTED_CODE_LENGTH,
  fenceLanguageName,
  highlightCodeRuns,
  resolveCodeLanguage,
} from './code-highlight';

describe('fenceLanguageName', () => {
  it('reads the fence info word, with braces, a leading dot, or a title', () => {
    expect(fenceLanguageName('ts')).toBe('ts');
    expect(fenceLanguageName('.ts')).toBe('ts');
    expect(fenceLanguageName('{.ts}')).toBe('ts');
    expect(fenceLanguageName('ts title="src/main.ts"')).toBe('ts');
    expect(fenceLanguageName('  python  ')).toBe('python');
    expect(fenceLanguageName('JSON')).toBe('JSON');
  });

  it('treats plain-text labels and empty info as no language', () => {
    for (const word of ['', '   ', 'text', 'plaintext', 'txt', 'none', 'console', 'output']) {
      expect(fenceLanguageName(word)).toBeNull();
    }
  });

  it('maps jsonc to the JSON grammar', () => {
    expect(fenceLanguageName('jsonc')).toBe('json');
  });
});

describe('resolveCodeLanguage', () => {
  it('resolves fences to the notebook registry languages', () => {
    expect(resolveCodeLanguage('ts')?.name).toBe('TypeScript');
    expect(resolveCodeLanguage('typescript')?.name).toBe('TypeScript');
    expect(resolveCodeLanguage('python')?.name).toBe('Python');
    expect(resolveCodeLanguage('js')?.name).toBe('Javascript');
    expect(resolveCodeLanguage('md')?.name).toBe('Markdown');
    expect(resolveCodeLanguage('mts')?.name).toBe('TypeScript');
    expect(resolveCodeLanguage('python3')?.name).toBe('Python');
    expect(resolveCodeLanguage('sh')?.name).toBe('Shell');
  });

  it('returns null for unknown languages and plain text', () => {
    expect(resolveCodeLanguage('definitely-not-a-language')).toBeNull();
    expect(resolveCodeLanguage('')).toBeNull();
    expect(resolveCodeLanguage('text')).toBeNull();
  });
});

/** The class names `jupyterHighlightStyle` gives a CSS variable's tokens. */
function classesUsing(cssVariable: string): string[] {
  const rules = jupyterHighlightStyle.module?.getRules() ?? '';
  return Array.from(rules.matchAll(/\.([^\s{]+)\s*\{([^}]*)\}/g))
    .filter(([, , body]) => body!.includes(cssVariable))
    .map(([, name]) => name!);
}

describe('highlightCodeRuns', () => {
  const spec = resolveCodeLanguage('ts');
  if (!spec) throw new Error('TypeScript should resolve');

  it('splits code into style runs that keep the source text intact', async () => {
    const code = 'const answer = 42; // the answer';
    const runs = await highlightCodeRuns(code, spec);
    expect(runs).not.toBeNull();
    expect(runs!.map(run => run.text).join('')).toBe(code);

    // `const` is a keyword, and keywords use the notebook's keyword color.
    const keywordClasses = classesUsing('--jp-mirror-editor-keyword-color');
    expect(keywordClasses.length).toBeGreaterThan(0);
    const keywordRun = runs!.find(run => run.text === 'const');
    expect(keywordRun).toBeDefined();
    expect(keywordClasses).toContain(keywordRun!.className);
  });

  it('keeps UTF-16 offsets right after non-ASCII text', async () => {
    // The grammar reports UTF-16 code units; `café` and the moon must not
    // shift the ranges handed to `slice`.
    const code = '// café 🌙\nconst x = 1;';
    const runs = await highlightCodeRuns(code, spec);
    expect(runs).not.toBeNull();
    expect(runs!.map(run => run.text).join('')).toBe(code);
    expect(runs!.find(run => run.text === 'const')?.className).toBeTruthy();
  });

  it('leaves fences beyond the length limit plain', async () => {
    const code = `const x = 1;\n${'// pad\n'.repeat(MAX_HIGHLIGHTED_CODE_LENGTH)}`;
    expect(code.length).toBeGreaterThan(MAX_HIGHLIGHTED_CODE_LENGTH);
    expect(await highlightCodeRuns(code, spec)).toBeNull();
  });
});
