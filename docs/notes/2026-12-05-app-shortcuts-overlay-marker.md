## 2026-12-05, App shortcuts text marked for the overlay (#1082)

- ganymede-ui#1170 turns the shortcuts list into a read-only overlay with its own key. docs/app.md keeps its current text, which stays right for the released apps, and gains an `**Unreleased in ganymede-ui.**` note describing the overlay. An HTML-comment marker is allowed only in site/index.html; `check-unreleased` wants a `> [!NOTE]` block in Markdown.
- Round 2 review: Customize… opens the shortcuts sheet in a browser; key named per platform; ⋯ menu and palette entry points listed.
