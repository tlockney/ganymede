// drawPlotly (.vitepress/theme/plotly.ts) draws the Plotly figures on the
// site (#1186). Run against a stub document and a stub Plotly, as
// cdp-kernel's test/docs-plotly.test.ts does for its copy.
import { afterEach, test } from "node:test";
import assert from "node:assert/strict";

const g = globalThis;
const saved = { document: g.document, Plotly: g.Plotly };

function figureEl(figure) {
  const classes = new Set();
  return {
    dataset: { figure: JSON.stringify(figure) },
    classList: { add: (c) => void classes.add(c), remove: (c) => void classes.delete(c), has: (c) => classes.has(c) },
    isConnected: true,
    children: [],
    appendChild(c) { c.parent = this; this.children.push(c); },
  };
}
// A root whose query honours the ":not([data-drawn])" in drawPlotly's selector.
const rootOf = (els) => ({
  querySelectorAll: (sel) => {
    assert.match(sel, /\.nb-plotly:not\(\[data-drawn\]\)/);
    return els.filter((el) => el.dataset.drawn === undefined);
  },
});

function stubDiv() {
  return {
    className: "",
    removed: false,
    get isConnected() { return !this.removed && !!this.parent?.isConnected; },
    remove() { this.removed = true; },
  };
}

/** Installs a stub document. Each script appended settles per `outcome()`. */
function stubDocument(outcome) {
  const scripts = [];
  g.document = {
    createElement(tag) {
      if (tag === "div") return stubDiv();
      assert.equal(tag, "script");
      return {
        removed: false,
        listeners: {},
        addEventListener(type, fn) { this.listeners[type] = fn; },
        remove() { this.removed = true; },
      };
    },
    head: {
      appendChild(s) {
        scripts.push(s);
        const result = outcome();
        queueMicrotask(() => {
          if (result === "load") g.Plotly = plotly;
          s.listeners[result]?.();
        });
      },
    },
  };
  return scripts;
}

// panelDrawn and attached are what the panel looked like when newPlot ran, which is when Plotly measures.
const calls = [];
const purged = [];
const plotly = {
  newPlot: async (el, data, layout, config) =>
    void calls.push({
      el, data, layout, config,
      panelDrawn: !!el.parent?.classList.has("nb-plotly-drawn"),
      attached: !!el.parent?.children.includes(el),
    }),
  purge: (el) => void purged.push(el),
};

afterEach(() => {
  calls.length = 0;
  purged.length = 0;
  for (const [k, v] of Object.entries(saved)) {
    if (v === undefined) delete g[k]; else g[k] = v;
  }
});

// The module keeps state (the load in flight, the plots drawn): each test loads its own copy.
let n = 0;
const fresh = async () => (await import(`../.vitepress/theme/plotly.ts?t=${n++}`)).drawPlotly;

test("a loaded plotly.js draws each figure and marks it drawn", async () => {
  const drawPlotly = await fresh();
  const scripts = stubDocument(() => "load");
  const figure = { data: [{ type: "surface" }], layout: { title: "t" } };
  const els = [figureEl(figure), figureEl(figure)];
  await drawPlotly(rootOf(els));
  assert.equal(scripts.length, 1);
  assert.equal(scripts[0].src.startsWith("https://cdn.plot.ly/"), true);
  assert.match(scripts[0].integrity, /^sha384-/);
  assert.equal(scripts[0].crossOrigin, "anonymous");
  assert.equal(calls.length, 2);
  for (const [i, el] of els.entries()) {
    assert.notEqual(el.dataset.drawn, undefined, "data-drawn");
    assert.ok(el.classList.has("nb-plotly-drawn"), "nb-plotly-drawn");
    assert.equal(el.children.length, 1, "one inner div");
    assert.equal(el.children[0].className, "nb-plotly-plot");
    assert.equal(calls[i].el, el.children[0], "Plotly draws in the inner div, not the panel");
    assert.notEqual(calls[i].el, el);
    assert.deepEqual(calls[i].data, figure.data);
    assert.deepEqual(calls[i].layout, figure.layout);
    assert.deepEqual(calls[i].config, { responsive: true, displaylogo: false, displayModeBar: "hover" });
    assert.ok(calls[i].panelDrawn, "the panel is marked drawn before newPlot measures the div");
    assert.ok(calls[i].attached, "the div is attached to the panel before newPlot measures it");
  }
});

test("on a desktop the modebar shows on hover only, not always over the title", async () => {
  const drawPlotly = await fresh();
  stubDocument(() => "load");
  await drawPlotly(rootOf([figureEl({ data: [] })]));
  assert.equal(calls[0].config.displayModeBar, "hover");
});

test("on a touch screen the modebar is off, so it can't cover the title", async () => {
  const drawPlotly = await fresh();
  stubDocument(() => "load");
  const g = globalThis;
  const before = g.matchMedia;
  g.matchMedia = (query) => ({ matches: query === "(hover: none)" });
  try {
    await drawPlotly(rootOf([figureEl({ data: [] })]));
  } finally {
    g.matchMedia = before;
  }
  assert.equal(calls[0].config.displayModeBar, false);
});

test("a figure drawn once isn't drawn again", async () => {
  const drawPlotly = await fresh();
  stubDocument(() => "load");
  const els = [figureEl({ data: [] })];
  await drawPlotly(rootOf(els));
  await drawPlotly(rootOf(els));
  assert.equal(calls.length, 1);
});

test("a failed load leaves the summary: nothing is marked and the script is removed", async () => {
  const drawPlotly = await fresh();
  const scripts = stubDocument(() => "error");
  const els = [figureEl({ data: [] })];
  await drawPlotly(rootOf(els));
  assert.equal(calls.length, 0);
  assert.equal(els[0].dataset.drawn, undefined);
  assert.ok(!els[0].classList.has("nb-plotly-drawn"));
  assert.equal(scripts.length, 1);
  assert.ok(scripts[0].removed, "the failed script is removed");
});

test("a draw after a failed load tries again with a new script", async () => {
  const drawPlotly = await fresh();
  let outcome = "error";
  const scripts = stubDocument(() => outcome);
  const els = [figureEl({ data: [{ type: "scatter" }] })];
  await drawPlotly(rootOf(els));
  assert.equal(calls.length, 0);
  outcome = "load";
  await drawPlotly(rootOf(els));
  assert.equal(scripts.length, 2, "a second script was appended");
  assert.equal(calls.length, 1);
  assert.ok(els[0].classList.has("nb-plotly-drawn"));
});

test("plots whose element has left the document are purged before the next draw", async () => {
  const drawPlotly = await fresh();
  stubDocument(() => "load");
  const gone = figureEl({ data: [] });
  await drawPlotly(rootOf([gone, figureEl({ data: [] })]));
  gone.isConnected = false;
  await drawPlotly(rootOf([figureEl({ data: [] })]));
  assert.deepEqual(purged, [gone.children[0]], "the inner div is purged, not the panel");
  await drawPlotly(rootOf([]));
  assert.deepEqual(purged, [gone.children[0]], "a purged plot isn't purged twice");
});

test("two draws that wait for the same load draw a figure once", async () => {
  const drawPlotly = await fresh();
  const scripts = stubDocument(() => "load");
  const els = [figureEl({ data: [] })];
  await Promise.all([drawPlotly(rootOf(els)), drawPlotly(rootOf(els))]);
  assert.equal(scripts.length, 1);
  assert.equal(calls.length, 1);
});

test("a root with no figure appends no script", async () => {
  const drawPlotly = await fresh();
  const scripts = stubDocument(() => "load");
  await drawPlotly(rootOf([]));
  assert.equal(scripts.length, 0);
  assert.equal(calls.length, 0);
});

/** Draws `root` with a newPlot that throws, without the warning on the console. */
async function drawFailing(drawPlotly, root) {
  const original = plotly.newPlot;
  plotly.newPlot = async () => { throw new Error("bad figure"); };
  const warn = console.warn;
  console.warn = () => {};
  try {
    await drawPlotly(root);
  } finally {
    plotly.newPlot = original;
    console.warn = warn;
  }
}

test("a figure that fails to draw is left as it was, with no empty panel", async () => {
  const drawPlotly = await fresh();
  stubDocument(() => "load");
  const els = [figureEl({ data: [] })];
  await drawFailing(drawPlotly, rootOf(els));
  assert.ok(!els[0].classList.has("nb-plotly-drawn"), "not marked drawn, so the summary stays");
  assert.equal(els[0].children.length, 1, "a div was attached");
  assert.ok(els[0].children.every((c) => c.removed), "the inner div is removed");
  assert.deepEqual(purged, [els[0].children[0]], "the failed div is purged, so Plotly releases its resize handler");
});

test("a figure that failed to draw isn't purged again by the next draw", async () => {
  const drawPlotly = await fresh();
  stubDocument(() => "load");
  const els = [figureEl({ data: [] })];
  await drawFailing(drawPlotly, rootOf(els));
  // The removed div is disconnected, so it'd be purged as gone if it were still listed.
  await drawPlotly(rootOf(els));
  assert.deepEqual(purged, [els[0].children[0]]);
});

test("a figure that left the page while plotly.js loaded isn't drawn", async () => {
  const drawPlotly = await fresh();
  stubDocument(() => "load");
  const gone = figureEl({ data: [] });
  const kept = figureEl({ data: [] });
  const drawing = drawPlotly(rootOf([gone, kept]));
  gone.isConnected = false; // before the script settles (a microtask)
  await drawing;
  assert.equal(calls.length, 1);
  assert.equal(calls[0].el, kept.children[0]);
  assert.equal(gone.children.length, 0);
  assert.equal(gone.dataset.drawn, undefined);
});
