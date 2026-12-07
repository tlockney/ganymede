## 2026-12-07, Nest the apps guide's pages in the sidebar (#1101)

ganymede-ui split its apps guide (`docs/apps.md`, about 2,200 lines)
into an overview and eight pages (ganymede-ui#1270). `levels.ts` now
nests those pages under "The Mac, iPad and iPhone apps" in "Use the
apps", as a VitePress nested sidebar item that starts closed and opens
on the overview's caret or on any of its pages.

`Page` takes optional `items` and `collapsed`, and `flatten()` lists a
group's pages with the nested ones after their parent. `uiUnplaced`
and llms.txt use it, so the nested pages count as placed, appear in
llms.txt under the overview, and get their Markdown copies. `levelOf`
doesn't: ganymede-ui's pages get no level by design, and no Ganymede
page is nested, so it would change nothing and no test could catch it. Until the split reaches
the fetched copy, the overview has nothing nested and the sidebar looks
as before; a copy with the split pages but no `apps.md` lists them flat.

`programs.md` and `app.md` linked anchors on the old page; they now
link the pages that hold those sections, so this lands after
ganymede-ui's split, or those links 404 until it does. Checked with a local copy of
the split (`GANYMEDE_UI_DIR=... npm run fetch-ui`): `vitepress build`
passes, every `#anchor` link from ganymede-ui's pages, `programs.md`
and `app.md` matches an id in the built HTML, and llms.txt lists the
nested pages.
