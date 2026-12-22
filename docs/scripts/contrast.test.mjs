// Text colours in the docs theme (docs/.vitepress/theme/custom.css) against
// the backgrounds VitePress draws them on, at WCAG AA's 4.5:1.
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const css = readFileSync(new URL("../.vitepress/theme/custom.css", import.meta.url), "utf8");

// The `--vp-c-*: #rrggbb` values of one theme's block.
function palette(selector) {
  const start = css.indexOf(`\n${selector} {`);
  assert.notEqual(start, -1, `${selector} is in custom.css`);
  const block = css.slice(start, css.indexOf("\n}", start));
  return Object.fromEntries([...block.matchAll(/--vp-c-([\w-]+): (#[0-9a-f]{6});/g)].map((m) => [m[1], m[2]]));
}

function luminance(hex) {
  const [r, g, b] = [1, 3, 5].map((i) => {
    const c = parseInt(hex.slice(i, i + 2), 16) / 255;
    return c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4;
  });
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

function contrast(a, b) {
  const [hi, lo] = [luminance(a), luminance(b)].sort((x, y) => y - x);
  return (hi + 0.05) / (lo + 0.05);
}

test("contrast matches WCAG's own endpoints", () => {
  assert.equal(contrast("#000000", "#ffffff"), 21);
  assert.equal(contrast("#fbf9f5", "#fbf9f5"), 1);
});

// text-3 is the code blocks' language label and line numbers, which sit on
// bg-alt (#1210).
for (const [theme, selector] of [["light", ":root"], ["dark", ".dark"]]) {
  const colors = palette(selector);
  for (const text of ["text-1", "text-2", "text-3", "brand-1"]) {
    for (const bg of ["bg", "bg-alt", "bg-elv", "bg-soft"]) {
      test(`${theme}: ${text} on ${bg} is at least 4.5:1`, () => {
        assert.ok(colors[text] && colors[bg], `${text} and ${bg} are hex colours in ${selector}`);
        const ratio = contrast(colors[text], colors[bg]);
        assert.ok(ratio >= 4.5, `${colors[text]} on ${colors[bg]} is ${ratio.toFixed(2)}:1`);
      });
    }
  }
}
