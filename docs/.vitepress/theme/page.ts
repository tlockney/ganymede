import { drawPlotly } from "./plotly.ts";
import { runWidgets } from "./widgets.ts";
import { attachZoom } from "./zoom.ts";

/** What runs on every page after it mounts or the route changes. */
export const pageSteps: readonly (() => unknown)[] = [attachZoom, runWidgets, drawPlotly];

export function attachPage(): void {
  // drawPlotly returns a promise; nothing waits on it.
  for (const step of pageSteps) void step();
}
