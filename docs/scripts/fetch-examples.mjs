// Renders example notebooks, saved with their outputs, as pages under
// docs/examples/, which VitePress publishes under /docs/examples/ (#689).
// The pages are not committed:
//
//   ganymede-ui  examples/01 Start Here.ipynb    -> examples/01-start-here.md
//   this repo    examples/journals/fremont/      -> examples/journal-fremont.md
//                (each output image)             -> examples/images/<page>-<n>.<ext>
//
// The apps' notebooks come from ganymede-ui's main; the agent journals
// from this repository, each with its prompts.md shown after the title.
// pages.json lists the pages and their titles, for the sidebar.
//
// A page shows each cell and what it showed when the notebook last ran.
// Markdown, text, JSON, errors, SVG and bitmaps render as they
// are. HTML renders in place, or, when it has a script, in a sandboxed
// iframe. A Plotly figure is drawn in the browser from its saved JSON
// (theme/plotly.ts), with its text summary until then. A widget needs a
// kernel, so the page says so instead (only
// cdp-kernel's reference pages, via fetch-cell-api.mjs, run theirs).
//
//   npm run fetch-examples
//   GANYMEDE_UI_DIR=~/src/ganymede-ui npm run fetch-examples
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

const docs = new URL("../", import.meta.url).pathname;
const out = join(docs, "examples");
const repo = "tlockney/ganymede-ui";

/** "01 Start Here.ipynb" -> "01-start-here". */
export function slugOf(file) {
  return file
    .replace(/\.ipynb$/, "")
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-|-$/g, "");
}

export const text = (v) => (Array.isArray(v) ? v.join("") : (v ?? ""));
// Terminal colours in tracebacks.
const plain = (s) => s.replace(/\x1b\[[0-9;]*m/g, "");

/** A fence long enough that `body` can't close it. */
function fence(body, lang) {
  const longest = Math.max(2, ...(body.match(/`{3,}/g) ?? []).map((f) => f.length));
  const f = "`".repeat(longest + 1);
  return `${f}${lang}\n${body.replace(/\n$/, "")}\n${f}`;
}

// Markdown that Vue mustn't read as a template (`{{ }}`): VitePress
// renders Markdown inside a block with blank lines around it.
const raw = (md) => `<div v-pre>\n\n${md.trim()}\n\n</div>`;

// Newlines too: a blank line would end the HTML block mid-attribute.
const attr = (s) =>
  s.replace(/&/g, "&amp;").replace(/"/g, "&quot;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/\n/g, "&#10;");

const escapeHtml = (s) => s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");

const viewMime = "application/vnd.jupyter.widget-view+json";

/** The widget models a notebook saved with its state, by model id. */
export const widgetsOf = (nb) => nb.metadata?.widgets?.["application/vnd.jupyter.widget-state+json"]?.state ?? {};

// State keys a model never changes. cdp-kernel's docs runner leaves them
// out of the per-output snapshot, so they come from the saved model.
const fixedKeys = new Set(["_esm", "_css", "_anywidget_id", "_model_name", "_model_module",
  "_model_module_version", "_view_name", "_view_module", "_view_module_version"]);

/**
 * The model behind widget output `o`, as its view should start: the state
 * the model had once the output's own cell ran, from the snapshot
 * cdp-kernel's docs runner saves with the output (`metadata.docs`).
 * Without one there's nothing to start from (the notebook's saved state is
 * as of its last cell), so undefined.
 */
export function widgetModel(o, widgets) {
  const saved = widgets[o.data[viewMime].model_id];
  const snapshot = o.metadata?.docs;
  if (!saved || !snapshot) return undefined;
  const fixed = Object.fromEntries(Object.entries(saved.state ?? {}).filter(([k]) => fixedKeys.has(k)));
  // A snapshot leaves its buffers out only when they equal the saved ones,
  // so the spread keeps those.
  return { ...saved, ...snapshot, state: { ...fixed, ...snapshot.state } };
}

/**
 * One output as Markdown. Images go in `files`, keyed by their path under
 * examples/, and the Markdown links them. `widgets` is the notebook's
 * saved widget state (widgetsOf).
 */
export function output(o, slug, files, widgets = {}) {
  if (o.output_type === "stream") return fence(plain(text(o.text)), "text");
  if (o.output_type === "error") {
    const trace = (o.traceback ?? []).map(plain).join("\n");
    return fence(trace || `${o.ename}: ${o.evalue}`, "text");
  }
  const data = o.data ?? {};
  if (data[viewMime]) {
    const model = widgetModel(o, widgets);
    // An anywidget with a snapshot runs on the page (theme/widgets.ts),
    // against that state, with no kernel behind it. Only cdp-kernel's docs
    // runner writes snapshots, so only its pages' widgets run here.
    if (model?.model_module === "anywidget" && typeof model.state?._esm === "string") {
      const sent = model.view_sent ? `As the kernel left it after the docs build sent ${attr(model.view_sent)} from the view. ` : "";
      return `<div class="nb-widget" v-pre data-model="${attr(JSON.stringify(model))}"></div>\n\n<p class="nb-note">${sent}Running from the saved notebook, with no kernel behind this page.</p>`;
    }
    return '::: info Widget\nAn interactive widget, which needs a running kernel. Open the notebook in the app to use it.\n:::';
  }
  // Before the images and HTML a Plotly bundle also carries: its HTML is a
  // script that loads plotly.js from a CDN, which the page doesn't run.
  const figure = data["application/vnd.plotly.v1+json"];
  if (figure !== undefined) {
    // Drawn in the browser (theme/plotly.ts); the summary shows until then,
    // and stays if plotly.js can't load. v-pre keeps Vue from reading `{{`
    // in a title; attr leaves no blank line or quote to end the element.
    const summary = text(data["text/plain"]);
    const pre = summary.trim() ? `\n\n<pre class="nb-plotly-summary" v-pre>${escapeHtml(plain(summary).replace(/\n$/, ""))}</pre>` : "";
    return `<div class="nb-plotly" v-pre data-figure="${attr(JSON.stringify(figure))}"></div>${pre}`;
  }
  for (const [mime, ext] of [["image/svg+xml", "svg"], ["image/png", "png"], ["image/jpeg", "jpg"]]) {
    if (!data[mime]) continue;
    const name = `images/${slug}-${files.size + 1}.${ext}`;
    files.set(name, ext === "svg" ? text(data[mime]) : Buffer.from(text(data[mime]).replace(/\s/g, ""), "base64"));
    return `<p class="nb-output"><img src="./${name}" alt="Output of the cell above (${mime})"></p>`;
  }
  if (data["text/html"]) {
    const html = text(data["text/html"]);
    // Anything that runs, styles the page, loads something, or keeps its
    // whitespace goes in a sandboxed frame with an opaque origin; the rest
    // is plain markup, shown in place.
    if (/<(script|style|link|iframe|object|embed|pre|textarea)\b|\son\w+\s*=/i.test(html)) {
      return `<iframe class="nb-output" title="Output of the cell above" sandbox="allow-scripts" loading="lazy" srcdoc="${attr(html)}"></iframe>`;
    }
    // A blank line would end the HTML block and turn the rest into Markdown.
    return `<div class="nb-output" v-pre>\n${html.trim().replace(/\n\s*\n/g, "\n")}\n</div>`;
  }
  if (data["text/markdown"]) return raw(text(data["text/markdown"]));
  if (data["application/json"]) return fence(JSON.stringify(data["application/json"], null, 2), "json");
  if (data["text/plain"]) return fence(plain(text(data["text/plain"])), "text");
  return "";
}

/**
 * The page for notebook `nb` (parsed .ipynb), named `file` in ganymede-ui's
 * examples/. Returns the Markdown and the images it links.
 */
export function render(nb, file, intro = appIntro(file)) {
  const slug = slugOf(file);
  const files = new Map();
  const lang = nb.metadata?.language_info?.name === "typescript" ? "ts" : (nb.metadata?.language_info?.name ?? "");
  const parts = [];
  const widgets = widgetsOf(nb);
  for (const [i, cell] of nb.cells.entries()) {
    const src = text(cell.source);
    if (cell.cell_type === "markdown") {
      // Right after the notebook's title, where it came from.
      const title = i === 0 ? src.match(/^# .*\n?/m) : null;
      if (title) {
        const at = title.index + title[0].length;
        parts.push(raw(src.slice(0, at)));
        parts.push(intro);
        if (src.slice(at).trim()) parts.push(raw(src.slice(at)));
      } else {
        parts.push(raw(src));
      }
    } else if (cell.cell_type === "code") {
      if (src.trim()) parts.push(fence(src, lang));
      for (const o of cell.outputs ?? []) {
        const md = output(o, slug, files, widgets);
        if (md) parts.push(md);
      }
    }
  }
  return { markdown: `${parts.join("\n\n")}\n`, files };
}

/** A notebook's title: its first heading, else its file name. */
export function titleOf(nb, file) {
  for (const cell of nb.cells) {
    const m = cell.cell_type === "markdown" && text(cell.source).match(/^# (.+)$/m);
    if (m) return m[1].trim();
  }
  return file.replace(/\.ipynb$/, "").replace(/^\d+\s+/, "");
}

/** What follows the title of one of the apps' notebooks. */
function appIntro(file) {
  const source = `https://github.com/${repo}/blob/main/examples/${encodeURIComponent(file)}`;
  return `> [!NOTE]\n> One of the notebooks the apps' **Open Example Notebooks** copies, shown with the outputs it saved when ganymede-ui last ran it. [The notebook](${source}) is in ganymede-ui.`;
}

/**
 * What follows the title of the journal in examples/journals/`name`/: where
 * it came from, and its prompts.md without the heading.
 */
export function journalIntro(name, prompts) {
  const source = `https://github.com/tlockney/ganymede/tree/main/examples/journals/${name}`;
  const body = prompts.replace(/^# .*\n+/, "").trim();
  return [
    `> [!NOTE]\n> A journal Claude Code kept with the [ganymede-journal plugin](../agent-journals.md), shown with the outputs of its last run. [The notebook, its data script and its prompts](${source}) are in examples/journals/.`,
    raw(`::: info What the person asked\n${body}\n:::`),
  ].join("\n\n");
}

/** A checkout of ganymede-ui's examples/, or the local one GANYMEDE_UI_DIR names. */
function checkout(tmp) {
  if (process.env.GANYMEDE_UI_DIR) return process.env.GANYMEDE_UI_DIR;
  const dir = join(tmp, "ganymede-ui");
  execFileSync("git", ["clone", "--quiet", "--depth", "1", "--filter=blob:none", "--sparse", `https://github.com/${repo}.git`, dir]);
  execFileSync("git", ["-C", dir, "sparse-checkout", "set", "--no-cone", "/examples/*.ipynb"]);
  const rev = execFileSync("git", ["-C", dir, "rev-parse", "--short", "HEAD"], { encoding: "utf8" }).trim();
  console.log(`${repo} ${rev}`);
  return dir;
}

// Run as a script, not imported by the test.
if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const tmp = mkdtempSync(join(tmpdir(), "examples-"));
  try {
    const dir = join(checkout(tmp), "examples");
    rmSync(out, { recursive: true, force: true });
    mkdirSync(join(out, "images"), { recursive: true });
    const notebooks = readdirSync(dir).filter((f) => f.endsWith(".ipynb")).sort();
    if (notebooks.length === 0) throw new Error(`${repo} has no examples/*.ipynb`);
    // The pages, in sidebar order, for config.mts.
    const pages = [];
    const write = (page, text, { markdown, files }) => {
      writeFileSync(join(out, `${page}.md`), markdown);
      for (const [name, body] of files) writeFileSync(join(out, name), body);
      pages.push({ text, link: `/examples/${page}` });
      console.log(`  ${page}.md${files.size ? ` (${files.size} images)` : ""}`);
    };
    for (const file of notebooks) {
      const nb = JSON.parse(readFileSync(join(dir, file), "utf8"));
      write(slugOf(file), titleOf(nb, file), render(nb, file));
    }
    // The agent journals, one notebook each, titled by their prompts.md
    // ("# Prompts: Fremont Bridge" -> "Journal: Fremont Bridge").
    const journals = join(docs, "..", "examples", "journals");
    for (const name of readdirSync(journals, { withFileTypes: true }).filter((d) => d.isDirectory()).map((d) => d.name).sort()) {
      const [file] = readdirSync(join(journals, name, "journal")).filter((f) => f.endsWith(".ipynb"));
      const nb = JSON.parse(readFileSync(join(journals, name, "journal", file), "utf8"));
      const prompts = readFileSync(join(journals, name, "prompts.md"), "utf8");
      const title = `Journal: ${prompts.match(/^# Prompts: (.+)$/m)?.[1] ?? name}`;
      write(`journal-${name}`, title, render(nb, `journal-${name}.ipynb`, journalIntro(name, prompts)));
    }
    writeFileSync(join(out, "pages.json"), `${JSON.stringify(pages, null, 2)}\n`);
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
}
