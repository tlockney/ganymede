// llms.txt and the pages' Markdown copies (docs/.vitepress/llms.ts).
import { test } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { llmsTxt, markdownPath, rewriteLinks, sourceOf, summaryOf, writeLlms } from "../.vitepress/llms.ts";

test("a summary is the first sentence of the first paragraph of prose", () => {
  const md = [
    "# Install",
    "",
    "> [!NOTE]",
    "> **Unreleased.** Not this.",
    "",
    "```sh",
    "ganymede serve",
    "",
    "not this either.",
    "```",
    "",
    "<!-- nor this -->",
    "",
    "Ganymede is **one** [binary](install.md), `ganymede`. It runs anywhere.",
  ].join("\n");
  assert.equal(summaryOf(md), "Ganymede is one binary, `ganymede`.");
});

test("a summary skips lists and tables, and keeps snake_case", () => {
  assert.equal(summaryOf("# A\n\n- item\n\n| a |\n\nServes jupyter_server's API: all of it."), "Serves jupyter_server's API.");
  assert.equal(summaryOf("# A\n\n- only a list"), "");
});

test("sources and copies follow the sidebar links", () => {
  assert.equal(sourceOf("/"), "README.md");
  assert.equal(markdownPath("/"), "index.md");
  assert.equal(sourceOf("/ganymede-ui/apps"), "ganymede-ui/apps.md");
  assert.equal(markdownPath("/cell-api/jupyter"), "cell-api/jupyter.md");
});

test("llms.txt lists the built pages by group, background and contributors as optional", () => {
  const groups = [
    { text: "Get started", level: "intro", items: [{ text: "Overview", link: "/" }, { text: "Missing", link: "/ganymede-ui/gone" }] },
    { text: "Background", level: "background", items: [{ text: "Why", link: "/why" }] },
    { text: "Empty", level: "guide", items: [{ text: "Gone", link: "/gone" }] },
  ];
  const pages = { "README.md": "# Ganymede\n\nA server.", "why.md": "# Why\n\nBecause." };
  const txt = llmsTxt(groups, (s) => pages[s], "https://example.com/docs/", "A Jupyter server.");
  assert.equal(
    txt,
    [
      "# Ganymede",
      "",
      "> A Jupyter server.",
      "",
      "Each link is a page's Markdown source. The HTML page is the same URL without `.md`.",
      "",
      "## Get started",
      "",
      "- [Overview](https://example.com/docs/index.md): A server.",
      "",
      "## Optional: Background",
      "",
      "- [Why](https://example.com/docs/why.md): Because.",
      "",
    ].join("\n"),
  );
});

test("llms.txt lists nested pages after the page they sit under", () => {
  const groups = [
    { text: "Use the apps", level: "guide", items: [{ text: "Apps", link: "/apps", items: [{ text: "Mac", link: "/apps-mac" }] }, { text: "Python", link: "/python" }] },
  ];
  const pages = { "apps.md": "# A\n\nApps.", "apps-mac.md": "# M\n\nMac.", "python.md": "# P\n\nPython." };
  const txt = llmsTxt(groups, (s) => pages[s], "https://example.com/docs/", "D.");
  assert.match(txt, /- \[Apps\]\(https:\/\/example.com\/docs\/apps.md\): Apps.\n- \[Mac\]\(https:\/\/example.com\/docs\/apps-mac.md\): Mac.\n- \[Python\]/);
});

test("writeLlms writes the Markdown copy of a nested page", () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "llms-"));
  const docs = path.join(tmp, "docs");
  const out = path.join(tmp, "out");
  fs.mkdirSync(path.join(docs, "ui"), { recursive: true });
  fs.mkdirSync(out);
  fs.writeFileSync(path.join(docs, "ui", "apps.md"), "# A\n\nApps.");
  fs.writeFileSync(path.join(docs, "ui", "apps-mac.md"), "# M\n\nMac.");
  const groups = [{ text: "Apps", level: "guide", items: [{ text: "Apps", link: "/ui/apps", items: [{ text: "Mac", link: "/ui/apps-mac" }] }] }];
  writeLlms(out, docs, groups, "https://example.com/docs/", "D.");
  assert.equal(fs.readFileSync(path.join(out, "ui", "apps-mac.md"), "utf8"), "# M\n\nMac.");
  fs.rmSync(tmp, { recursive: true });
});

test("the copies' links and images are rewritten as the HTML's are", () => {
  const md = "See [install.sh](../site/install.sh), [Install](install.md#a) and ![x](images/a.svg).\n<img src=\"images/b.svg\">";
  const out = rewriteLinks(md, (href) => (href.endsWith(".md") || href.startsWith("install.md") ? undefined : `https://gh/${href}`));
  assert.equal(
    out,
    "See [install.sh](https://gh/../site/install.sh), [Install](install.md#a) and ![x](https://gh/images/a.svg).\n<img src=\"https://gh/images/b.svg\">",
  );
});

test("links in code blocks and code spans stay as written", () => {
  const md = ["Use `[a](b.md)` or [c](d.md).", "", "```md", "[e](f.md)", "```", "", "[g](h.md)"].join("\n");
  const out = rewriteLinks(md, (href) => `X/${href}`);
  assert.equal(out, ["Use `[a](b.md)` or [c](X/d.md).", "", "```md", "[e](f.md)", "```", "", "[g](X/h.md)"].join("\n"));
});
