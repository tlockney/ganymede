// The relative specifiers a built module loads before it runs (#1158), for
// check-agent-reference.mjs's walk of the start-up import graph.

/**
 * Static `import ... from "./x.js"`, `import "./x.js"` and re-export
 * (`export {x} from "./x.js"`, `export * from "./x.js"`) specifiers, not
 * `import(...)`.
 */
export function staticImports(code) {
  const specifiers = [];
  const re =
    /\b(?:import\s*(?:[^;()]*?\bfrom\s*)?|export\s*(?:\*(?:\s*as\s+[\w$]+)?|\{[^}]*\})\s*from\s*)["'](\.{1,2}\/[^"']+)["']/g;
  for (const match of code.matchAll(re)) specifiers.push(match[1]);
  return specifiers;
}
