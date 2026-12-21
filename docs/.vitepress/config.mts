// Builds docs/*.md into <site>/docs/ (see .github/workflows/pages.yml). The
// Markdown stays the source of truth and keeps working on GitHub; this file
// only adds navigation and rewrites links that leave docs/. The theme is
// cdp-kernel.org's, so the two related sites read alike.
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { defineConfig } from "vitepress";
import { type Group, groups, uiUnplaced } from "./levels.ts";
import { writeLlms } from "./llms.ts";
import { notesPlugin } from "./notes.ts";
import { themedImages, writeThemedSvgs } from "./themed.ts";

const repo = "https://github.com/tlockney/ganymede";
const uiRepo = "https://github.com/tlockney/ganymede-ui";
// Where the site is served: the custom domain set in the repository's Pages
// settings. Its path becomes the docs' base, so it must match the domain
// Pages serves from, or every asset 404s and the docs render unstyled.
const site = (process.env.SITE_URL ?? "https://ganymede-server.com").replace(/\/$/, "");
const base = `${new URL(site).pathname.replace(/\/$/, "")}/docs/`;
const docsDir = path.resolve(import.meta.dirname, "..");
const repoDir = path.resolve(docsDir, "..");
writeThemedSvgs(docsDir);

// ganymede-ui's docs/*.md, copied here by `npm run fetch-ui` (not
// committed) and published under /docs/ganymede-ui/. Without the copy the
// site builds without them.
const uiDir = path.join(docsDir, "ganymede-ui");
const uiPages = fs.existsSync(uiDir)
  ? fs.readdirSync(uiDir).filter((f) => f.endsWith(".md")).map((f) => f.replace(/\.md$/, "")).sort()
  : [];
const uiExtra = uiUnplaced(uiPages);
if (uiPages.length === 0) console.warn("docs/ganymede-ui/ is empty; run `npm run fetch-ui` to include ganymede-ui's docs.");
if (uiExtra.length) console.warn(`ganymede-ui pages not placed in levels.ts, listed under "ganymede-ui": ${uiExtra.join(", ")}`);

// The example pages `npm run fetch-examples` rendered, as it lists them in
// docs/examples/pages.json. Their names follow ganymede-ui's notebooks, so
// the sidebar is built from the list and a link to one that's gone warns.
const examplesFile = path.join(docsDir, "examples", "pages.json");
const examplePages: { text: string; link: string }[] = fs.existsSync(examplesFile) ? JSON.parse(fs.readFileSync(examplesFile, "utf8")) : [];
if (examplePages.length === 0) console.warn("docs/examples/ is empty; run `npm run fetch-examples` to include the example pages.");

function titleOf(file: string): string {
  const heading = fs.readFileSync(file, "utf8").match(/^# (.+)$/m);
  return heading ? heading[1].trim() : path.basename(file, ".md");
}

// The sidebar's groups, and a page ganymede-ui added that levels.ts
// doesn't place yet. llms.txt follows the same order.
const description = "A Jupyter server in Rust for TypeScript notebooks, agent journals, and the Ganymede apps.";
const sidebarGroups: Group[] = [
  ...groups((name) => uiPages.includes(name), examplePages),
  ...(uiExtra.length
    ? [{ text: "ganymede-ui", level: "guide" as const, items: uiExtra.map((name) => ({ text: titleOf(path.join(uiDir, `${name}.md`)), link: `/ganymede-ui/${name}` })) }]
    : []),
];

// Pages link to each other as `install.md`, which VitePress resolves. Links
// to anything else (crates/, validation/) point at files VitePress doesn't
// publish, so send them to GitHub. ganymede-ui's pages sit in its docs/,
// so their links resolve against that repository.
function externalHref(href: string, page: string): string | undefined {
  if (/^[a-z][a-z0-9+.-]*:|^#|^\//i.test(href)) return;
  const [target, hash = ""] = href.split(/(?=#)/);
  const abs = path.resolve(path.dirname(page), target);
  const kind = target.endsWith("/") ? "tree" : "blob";
  if (page.startsWith(uiDir + path.sep)) {
    if (path.dirname(abs) === uiDir && abs.endsWith(".md") && fs.existsSync(abs)) return;
    const rel = path.posix.join("docs", path.relative(uiDir, abs).split(path.sep).join("/"));
    return `${uiRepo}/${kind}/main/${rel}${hash}`;
  }
  if (abs.startsWith(docsDir + path.sep) && abs.endsWith(".md")) return;
  const rel = path.relative(repoDir, abs).split(path.sep).join("/");
  return `${repo}/${kind}/main/${rel}${hash}`;
}

export default defineConfig({
  title: "Ganymede",
  description,
  base,
  cleanUrls: true,
  rewrites: { "README.md": "index.md" },
  // Log entries are not pages of their own; notes.ts puts them on notes.md.
  srcExclude: ["notes/**", "scripts/**"],
  // A link into ganymede-ui's pages fails only the page it names, which
  // that repository can rename: without the copy, or after a rename, warn
  // instead of failing this site's build.
  ignoreDeadLinks: [
    (link: string) => {
      const m = link.match(/(?:^|\/)ganymede-ui\/([^/#?]+?)(?:\.md)?(?:[#?].*)?$/);
      if (!m || uiPages.includes(m[1])) return false;
      console.warn(`ganymede-ui has no docs/${m[1]}.md; the link to it is dead.`);
      return true;
    },
    // Likewise a link to an example page that wasn't rendered.
    (link: string) => {
      const m = link.match(/(?:^|\/)examples\/([^/#?]+?)(?:\.md)?(?:[#?].*)?$/);
      if (!m || examplePages.some((p) => p.link === `/examples/${m[1]}`)) return false;
      console.warn(`No example page ${m[1]}; the link to it is dead.`);
      return true;
    },
  ],
  sitemap: { hostname: `${site}/docs/` },
  // llms.txt and each page's Markdown, beside the HTML (llms.ts). The
  // Pages workflow also copies llms.txt to the site's root.
  // The development log is built by notes.ts, not from notes.md alone, so
  // it isn't listed.
  buildEnd: (config) =>
    writeLlms(
      config.outDir,
      docsDir,
      sidebarGroups.map((g) => ({ ...g, items: g.items.filter((p) => p.link !== "/notes") })),
      `${site}/docs/`,
      description,
      externalHref,
    ),
  // The landing page's icon, from site/, served at the site's root.
  head: [["link", { rel: "icon", href: `${new URL(site).pathname.replace(/\/$/, "")}/favicon.svg`, type: "image/svg+xml" }]],
  markdown: {
    config(md) {
      themedImages(md, docsDir);
      const render = md.renderer.rules.link_open ?? ((tokens, i, opts, _env, self) => self.renderToken(tokens, i, opts));
      md.renderer.rules.link_open = (tokens, i, opts, env, self) => {
        const token = tokens[i];
        const href = token.attrGet("href");
        const external = href && externalHref(href, env.path);
        if (external) token.attrSet("href", external);
        return render(tokens, i, opts, env, self);
      };
    },
  },
  // Swap in a theme component that folds the "On this page" outline; see
  // theme/OutlineItem.vue. notesPlugin builds the development log page.
  vite: {
    plugins: [notesPlugin(docsDir)],
    resolve: {
      alias: [
        {
          find: /^.*\/VPDocOutlineItem\.vue$/,
          replacement: fileURLToPath(new URL("./theme/OutlineItem.vue", import.meta.url)),
        },
      ],
    },
  },
  themeConfig: {
    // The title and Home go to the landing page at the site's root, outside
    // the docs' base. target keeps VitePress's router from handling the
    // click as a docs route.
    logoLink: { link: `${site}/`, target: "_self" },
    nav: [
      { text: "Home", link: `${site}/`, target: "_self", noIcon: true },
      { text: "Get started", link: "/install" },
      { text: "Apps", link: "/app" },
      { text: "Agents", link: "/agent-journals" },
      { text: "Examples", link: "/examples" },
      { text: "Reference", link: "/reference" },
      { text: "Roadmap", link: "/roadmap" },
    ],
    // Groups start open, so every page shows without a click, except the
    // background and contributors' groups, which most readers don't need.
    sidebar: sidebarGroups.map(({ text, level, items }) => ({
      text,
      items,
      collapsed: level === "background" || level === "contributor",
    })),
    outline: [2, 3],
    search: {
      provider: "local",
      options: {
        // The development log is history for contributors, not docs, so
        // search leaves it out (#192).
        _render: (src, env, md) => (env.relativePath === "notes.md" ? "" : md.render(src, env)),
      },
    },
    editLink: {
      // Serialized into the client bundle, so it can't use this module's
      // constants.
      // The cell API pages are generated from doc comments
      // (docs/scripts/fetch-cell-api.mjs), so they link to those. The
      // exception is charts.md, which is hand-written in cdp-kernel's
      // docs/charts.md and edited there.
      pattern: ({ filePath }) =>
        filePath.startsWith("ganymede-ui/")
          ? `https://github.com/tlockney/ganymede-ui/edit/main/docs/${filePath.slice("ganymede-ui/".length)}`
          : filePath === "cell-api/charts.md"
            ? "https://github.com/tlockney/cdp-kernel/edit/main/docs/charts.md"
            : filePath === "cell-api/device.md"
              ? "https://github.com/tlockney/ganymede-ui/blob/main/packages/device/src/device.ts"
              : filePath.startsWith("cell-api/")
                ? "https://github.com/tlockney/cdp-kernel/tree/main/runtime"
                : `https://github.com/tlockney/ganymede/edit/main/docs/${filePath}`,
      text: "Edit this page on GitHub",
    },
    socialLinks: [{ icon: "github", link: repo }],
    footer: { message: "MIT license." },
  },
});
