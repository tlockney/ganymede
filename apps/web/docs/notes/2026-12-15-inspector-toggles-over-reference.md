## 2026-12-15, Variables and Agent toggles over the API Reference (#1307)

With the API Reference up, the Variables and Agent toggles (palette rows,
`toggle-variables` / `toggle-agent`, toolbar ⋯ menu items) now work like `⌃⌥0`
(#1259): they close the reference and show the inspector on that tab, never
hide it. The rule lives in `toggleInspectorTab`, so every entry point gets
it (`!referenceUp` in the `setInspectorOpen` updater; callers already clear the
reference). The palette rows read "Show
Variables" / "Show Agent" while the reference is up (`PaletteContext.reference`),
and the toolbar menu's labels ignore the inspector's state under the reference.
