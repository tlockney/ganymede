// What the theme runs on every page (docs/.vitepress/theme/page.ts).
import { test } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import { attachPage, pageSteps } from "../.vitepress/theme/page.ts";
import { drawPlotly } from "../.vitepress/theme/plotly.ts";
import { runWidgets } from "../.vitepress/theme/widgets.ts";
import { attachZoom } from "../.vitepress/theme/zoom.ts";

test("every page draws Plotly charts", () => {
  assert.ok(pageSteps.includes(drawPlotly));
});

test("every page runs the widgets", () => {
  assert.ok(pageSteps.includes(runWidgets));
});

test("every page attaches image zoom", () => {
  assert.ok(pageSteps.includes(attachZoom));
});

test("attachPage runs every step, in order", () => {
  const ran = [];
  const steps = [() => ran.push("a"), async () => ran.push("b"), () => ran.push("c")];
  attachPage(steps);
  assert.deepEqual(ran, ["a", "b", "c"]);
});

test("attachPage runs the page steps by default", () => {
  // Without an argument it must use pageSteps: the default is the only
  // path the theme takes.
  const src = fs.readFileSync(new URL("../.vitepress/theme/page.ts", import.meta.url), "utf8");
  assert.match(src, /attachPage\(steps: .+ = pageSteps\)/);
});

// The theme's setup() needs Vue and VitePress, which these Node tests don't
// load, so check its source: it must run the steps on mount and on a route
// change.
test("the theme runs the page steps on mount and on route change", () => {
  const src = fs.readFileSync(new URL("../.vitepress/theme/index.ts", import.meta.url), "utf8");
  assert.match(src, /^\s*onMounted\(\(\) => attachPage\(\)\);/m);
  assert.match(src, /^\s*watch\(\(\) => route\.path, \(\) => nextTick\(\(\) => attachPage\(\)\)\);/m);
});
