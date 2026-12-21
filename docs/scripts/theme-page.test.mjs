// What the theme runs on every page (docs/.vitepress/theme/page.ts).
import { test } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import { pageSteps } from "../.vitepress/theme/page.ts";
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

// The theme's setup() needs Vue and VitePress, which these Node tests don't
// load, so check its source: it must run the steps on mount and on a route
// change.
test("the theme runs the page steps on mount and on route change", () => {
  const src = fs.readFileSync(new URL("../.vitepress/theme/index.ts", import.meta.url), "utf8");
  assert.match(src, /onMounted\(attachPage\)/);
  assert.match(src, /nextTick\(attachPage\)/);
});
