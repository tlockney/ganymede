## 2026-12-23, Mac UI tests keep the pasteboard's type order (#1223)

`savePasteboard()` kept each item's types in a Dictionary, so
`restorePasteboard(_:)` wrote them back in arbitrary order, and an app that
takes the first type it can read might then paste plain text where it pasted
rich text before. Both now keep an array of type and data pairs, in
`item.types`' order. `MacPasteboardUITests` checks two items of eight types
each, without launching the app.
