// The start-up graph walk in check-agent-reference.mjs (#1158, static-imports.mjs): which
// specifiers it follows, so a module that only re-exports the reference
// chunk still counts as loading it.
import { describe, expect, it } from 'vitest';
import { staticImports } from './static-imports.mjs';

describe('check-agent-reference staticImports', () => {
  it('follows static imports and re-exports, not dynamic imports', () => {
    const code = [
      'import{a as b}from"./a.js";',
      'import "./b.js";',
      'export{d}from"./c.js";',
      'export * from "./d.js";',
      'export*as ns from"../e.js";',
      'const lazy=()=>import("./lazy.js");',
      'import x from "pkg";',
    ].join('\n');

    expect(staticImports(code)).toEqual(['./a.js', './b.js', './c.js', './d.js', '../e.js']);
  });
});
