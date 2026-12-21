import { drawPlotly } from "./plotly.ts";
import { runWidgets } from "./widgets.ts";
import { attachZoom } from "./zoom.ts";

/** What runs on every page after it mounts or the route changes. */
export const pageSteps: readonly (() => unknown)[] = [attachZoom, runWidgets, drawPlotly];

/** Runs the steps in order; `steps` is for the tests. */
export function attachPage(steps: readonly (() => unknown)[] = pageSteps): void {
  // drawPlotly returns a promise; nothing waits on it.
  for (const step of steps) void step();
}
