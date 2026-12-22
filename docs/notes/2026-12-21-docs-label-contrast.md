## 2026-12-21, Docs code-block labels at 4.5:1 in light mode (#1210)

The docs' light `--vp-c-text-3` is now `#62687e`, was `#6b7188`. VitePress colours a code block's language label and line numbers with `text-3` and draws the block on `bg-alt` (`#f3eee4`), where the old value reached 4.18:1; the new one reaches 4.78:1. The rebrand (#1209) measured this pair and left it for this issue. Other uses of `text-3` (outline and sidebar arrows, external-link icons, input placeholders) darken slightly too.

`docs/scripts/contrast.test.mjs` reads the hex colours from `custom.css` and checks the three text colours and `brand-1` on every background the theme sets, light and dark, at WCAG AA's 4.5:1. It covers the colours set as hex in `custom.css`, not the ones VitePress adds itself (code syntax colours, the level badges).
