// The sidebar's groups (docs/.vitepress/levels.ts): each of ganymede-ui's
// pages shows once, whether levels.ts places it or not.
import { test } from "node:test";
import assert from "node:assert/strict";
import { flatten, groups, levelOf, uiUnplaced } from "../.vitepress/levels.ts";

const links = (has) => groups(has).flatMap((g) => flatten(g.items).map((p) => p.link));
const appsPages = ["apps-mac", "apps-mac-automation", "apps-ipad-iphone", "apps-machines", "apps-code", "apps-journal", "apps-duckdb", "apps-publish"];

test("each copied ganymede-ui page shows once", () => {
  const pages = ["apps", ...appsPages, "architecture", "deploying", "device", "python", "releasing", "shortcuts", "new-page"];
  const placed = links((name) => pages.includes(name)).filter((l) => l.startsWith("/ganymede-ui/"));
  const extra = uiUnplaced(pages).map((name) => `/ganymede-ui/${name}`);
  const all = [...placed, ...extra].sort();
  assert.deepEqual(all, pages.map((name) => `/ganymede-ui/${name}`).sort());
  assert.deepEqual(uiUnplaced(pages), ["new-page"]);
});

test("the Python page follows the apps page in Use the apps", () => {
  const items = groups().find((g) => g.text === "Use the apps").items.map((p) => p.link);
  assert.equal(items[items.indexOf("/ganymede-ui/apps") + 1], "/ganymede-ui/python");
});

test("the apps guide's pages nest under its overview, closed", () => {
  const apps = groups().find((g) => g.text === "Use the apps").items.find((p) => p.link === "/ganymede-ui/apps");
  assert.deepEqual(
    apps.items.map((p) => p.link),
    appsPages.map((name) => `/ganymede-ui/${name}`),
  );
  assert.equal(apps.collapsed, true);
});

test("before the split, the apps overview has nothing nested", () => {
  const apps = groups((name) => name === "apps").find((g) => g.text === "Use the apps").items.find((p) => p.link === "/ganymede-ui/apps");
  assert.equal(apps.items, undefined);
  assert.deepEqual(uiUnplaced(["apps"]), []);
});

test("without the apps overview, its pages are listed flat", () => {
  const items = groups((name) => name !== "apps").find((g) => g.text === "Use the apps").items.map((p) => p.link);
  for (const name of appsPages) assert.ok(items.includes(`/ganymede-ui/${name}`), name);
});

test("pages the copy lacks are left out", () => {
  assert.ok(!links(() => false).some((l) => l.startsWith("/ganymede-ui/")));
});

test("no link appears twice", () => {
  const all = links();
  assert.equal(new Set(all).size, all.length);
});

test("ganymede-ui pages get no level", () => {
  assert.equal(levelOf("ganymede-ui/releasing.md"), undefined);
  assert.equal(levelOf("releasing.md"), "contributor");
});

test("example pages are guides", () => {
  assert.equal(levelOf("examples/01-start-here.md"), "guide");
  assert.equal(levelOf("examples.md"), "guide");
});

test("the chart gallery sits after jupyter in Cell APIs", () => {
  const all = links(() => true);
  assert.equal(all.indexOf("/cell-api/charts"), all.indexOf("/cell-api/jupyter") + 1);
});
