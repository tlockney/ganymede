## 2026-12-23, a test for the one-tab term of onlyUnusedPage (#1250)

`onlyUnusedPage` returns a page only while its tab is the window's only one, but every test of it had one tab. A new test opens a second tab and expects `nil` with either tab selected, both pages still unused.
