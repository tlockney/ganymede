import { test } from "node:test";
import assert from "node:assert/strict";
import { render, slugOf, titleOf } from "./fetch-examples.mjs";

const nb = (cells) => ({ metadata: { language_info: { name: "typescript" } }, cells });

test("slugOf", () => {
  assert.equal(slugOf("03 Charts and Diagrams.ipynb"), "03-charts-and-diagrams");
});

test("Markdown cells are kept from Vue, and the source note follows the title", () => {
  const { markdown } = render(nb([{ cell_type: "markdown", source: ["# Title\n", "{{ x }}"] }]), "01 A.ipynb");
  assert.match(markdown, /^<div v-pre>\n\n# Title\n\n<\/div>\n\n> \[!NOTE\]/);
  assert.match(markdown, /<div v-pre>\n\n\{\{ x \}\}\n\n<\/div>\n$/);
  assert.match(markdown, /\[The notebook\]\(https:\/\/github\.com\/tlockney\/ganymede\/blob\/main\/apps\/web\/examples\/01%20A\.ipynb\)/);
});

test("outputs", () => {
  const { markdown, files } = render(
    nb([
      { cell_type: "markdown", source: "# T" },
      {
        cell_type: "code",
        source: "x",
        outputs: [
          { output_type: "stream", text: ["a\n"] },
          { output_type: "error", ename: "E", evalue: "v", traceback: ["\x1b[31mE: v\x1b[0m"] },
          { output_type: "execute_result", data: { "image/svg+xml": "<svg/>", "text/plain": "x" } },
          { output_type: "display_data", data: { "image/png": "aGk=\n" } },
          { output_type: "display_data", data: { "text/html": "<b>1</b>\n\n<i>2</i>" } },
          { output_type: "display_data", data: { "text/html": "<div></div><script>alert(1)</script>" } },
          { output_type: "display_data", data: { "text/html": "<style>p{}</style>" } },
          { output_type: "display_data", data: { "text/html": "<b onclick=\"x()\">b</b>" } },
          { output_type: "display_data", data: { "text/html": "<pre>a\n\nb</pre>" } },
          { output_type: "display_data", data: { "application/vnd.jupyter.widget-view+json": { model_id: "m" } } },
          { output_type: "execute_result", data: { "text/plain": "```" } },
        ],
      },
    ]),
    "02 B.ipynb",
  );
  assert.match(markdown, /```ts\nx\n```/);
  assert.match(markdown, /```text\na\n```/);
  assert.match(markdown, /```text\nE: v\n```/);
  assert.deepEqual([...files.keys()], ["images/02-b-1.svg", "images/02-b-2.png"]);
  assert.equal(files.get("images/02-b-2.png").toString(), "hi");
  assert.match(markdown, /<img src="\.\/images\/02-b-1\.svg"/);
  assert.match(markdown, /<div class="nb-output" v-pre>\n<b>1<\/b>\n<i>2<\/i>\n<\/div>/);
  assert.match(markdown, /sandbox="allow-scripts"[^>]*srcdoc="&lt;div&gt;&lt;\/div&gt;&lt;script&gt;alert\(1\)&lt;\/script&gt;"/);
  assert.equal(markdown.match(/<iframe /g).length, 4);
  assert.match(markdown, /srcdoc="&lt;pre&gt;a&#10;&#10;b&lt;\/pre&gt;"/);
  assert.match(markdown, /::: info Widget/);
  assert.match(markdown, /````text\n```\n````/);
});

test("titleOf", () => {
  assert.equal(titleOf(nb([{ cell_type: "markdown", source: "text\n# Start Here\n" }]), "01 Start Here.ipynb"), "Start Here");
  assert.equal(titleOf(nb([]), "02 Web APIs.ipynb"), "Web APIs");
});

test("a journal's intro carries its prompts", async () => {
  const { journalIntro } = await import("./fetch-examples.mjs");
  const intro = journalIntro("fremont", "# Prompts: x\n\nIn order.\n\n1. Ask {{ }}\n");
  assert.match(intro, /examples\/journals\/fremont\)/);
  assert.match(intro, /<div v-pre>\n\n::: info What the person asked\nIn order\.\n\n1\. Ask \{\{ \}\}\n:::\n\n<\/div>/);
  const { markdown } = render(nb([{ cell_type: "markdown", source: "# T\nrest" }]), "journal-fremont.ipynb", intro);
  assert.ok(markdown.indexOf("What the person asked") > markdown.indexOf("# T"));
  assert.ok(markdown.indexOf("What the person asked") < markdown.indexOf("rest"));
});

// Plotly bundles (#1186): the figure is drawn in the browser (theme/plotly.ts).
const plotlyBundle = (title) => ({
  output_type: "display_data",
  data: {
    "application/vnd.plotly.v1+json": { data: [{ type: "scatter", x: [1], y: [2] }], layout: { title: { text: title } } },
    "text/html": '<div id="p"></div><script src="https://cdn.plot.ly/plotly-4.3.1.min.js"></script><script>Plotly.newPlot("p", [])</script>',
    "image/png": "AAAA",
    "text/plain": "Plotly figure: scatter\n\nwith a blank line and <b>markup</b> & {{ x }}",
  },
});
const unescape = (s) => s.replace(/&#10;/g, "\n").replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&quot;/g, '"').replace(/&amp;/g, "&");

test("a Plotly output is a figure element and its summary, not an iframe, script or image", async () => {
  const { output } = await import("./fetch-examples.mjs");
  const title = 'a "quoted" <b>&amp;</b> {{ title }}\nline';
  const files = new Map();
  const md = output(plotlyBundle(title), "p", files);
  assert.match(md, /^<div class="nb-plotly" v-pre data-figure="[^"\n]*"><\/div>\n\n<pre class="nb-plotly-summary" v-pre>/);
  const figure = JSON.parse(unescape(md.match(/data-figure="([^"]*)"/)[1]));
  assert.equal(figure.layout.title.text, title);
  assert.ok(!/<iframe|<script|<img/i.test(md), md);
  assert.equal(files.size, 0);
  // The summary is escaped text, blank line included, inside a <pre> (which ends only at </pre>).
  assert.ok(md.includes("Plotly figure: scatter\n\nwith a blank line and &lt;b&gt;markup&lt;/b&gt; &amp; {{ x }}</pre>"), md);
});

test("a Plotly output without a text summary has just the figure", async () => {
  const { output } = await import("./fetch-examples.mjs");
  const o = plotlyBundle("t");
  delete o.data["text/plain"];
  const html = output(o, "p", new Map());
  assert.match(html, /<div class="nb-plotly"/);
  assert.doesNotMatch(html, /nb-plotly-summary/);
});

test("a page's Plotly cell keeps prose after it apart from the figure", async () => {
  const { withOutputs } = await import("./fetch-cell-api.mjs");
  const nb = { metadata: {}, cells: [{ cell_type: "code", source: "x", outputs: [plotlyBundle("t")] }] };
  const md = withOutputs("```ts cell\nx\n```\nAfter.\n", nb, "p", new Map());
  assert.match(md, /<\/pre>\n\nAfter\./);
  assert.match(md, /```\n\n<div class="nb-plotly"/);
});
