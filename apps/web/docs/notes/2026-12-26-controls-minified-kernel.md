## 2026-12-26, jupyter.controls in the built app (#1301)

Every `jupyter.controls` control showed a syntax error on the iPad. cdp-kernel
0.20.0 sent each control's view as the source of its own functions, and the
app's build minifies the kernel's Worker, which drops the names those sources
need. cdp-kernel 0.20.1 (cdp-kernel#609) sends fixed source text, so the app
moves to it.

cdp-kernel's own tests ran the kernel unminified, so nothing caught it.
`e2e/jupyter-controls.spec.ts` now runs all five controls with `interact` in
the built app, in light and dark. The WebKit e2e run picks it up too.
