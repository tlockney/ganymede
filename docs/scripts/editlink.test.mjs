// The "Edit this page on GitHub" link (docs/.vitepress/editlink.ts).
import { test } from "node:test";
import assert from "node:assert/strict";
import { editLink } from "../.vitepress/editlink.ts";

// VitePress ships themeConfig functions to the browser as source text, so
// the function has to work with nothing but its own body.
const serialized = new Function("return " + editLink.toString())();

const cases = [
  ["cell-api/charts.md", "https://github.com/tlockney/cdp-kernel/edit/main/docs/charts.md"],
  ["cell-api/device.md", "https://github.com/tlockney/ganymede/blob/main/apps/web/packages/device/src/device.ts"],
  ["cell-api/x.md", "https://github.com/tlockney/cdp-kernel/tree/main/runtime"],
  ["ganymede-ui/apps.md", "https://github.com/tlockney/ganymede/edit/main/apps/web/docs/apps.md"],
  ["install.md", "https://github.com/tlockney/ganymede/edit/main/docs/install.md"],
];

for (const [filePath, url] of cases) {
  test(`${filePath} links to ${url}`, () => {
    assert.equal(editLink({ filePath }), url);
  });
  test(`${filePath} links the same after serialization`, () => {
    assert.equal(serialized({ filePath }), url);
  });
}
