import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { describe, expect, it } from 'vitest';

/** jsdom doesn't load the stylesheet, so its rule for the open reference is read as text. */
describe('the reference over the notebook (#1178)', () => {
  const css = readFileSync(resolve(process.cwd(), 'src/styles/app.css'), 'utf8');
  const rule = /\.content\.reference-open > :not\(([^)]*)\)\s*\{([^}]*)\}/.exec(css);

  it('hides what is under it from sight and focus', () => {
    expect(rule).not.toBeNull();
    expect(rule![2]).toMatch(/visibility:\s*hidden/);
    expect(rule![1]).toContain('.reference-pane');
  });

  it('leaves the notices up: an error, the storage note and the update note', () => {
    for (const notice of ['.pane-notice', '.storage-notice', '.update-notice']) {
      expect(rule![1]).toContain(notice);
    }
  });

  it('draws the notices over the reference', () => {
    const z = (selector: string) => {
      const m = new RegExp(`\\n${selector.replace('.', '\\.')} \\{[^}]*z-index:\\s*(\\d+)`).exec(
        css,
      );
      return Number(m?.[1]);
    };
    const pane = z('.reference-pane');
    for (const notice of ['.pane-notice', '.storage-notice', '.update-notice']) {
      expect(z(notice)).toBeGreaterThan(pane);
    }
  });
});
