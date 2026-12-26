## 2026-12-26, web: the inspector key test waits up to 3 s for the inspector

`App.test.tsx > API Reference in the browser (#1178) > … > the inspector’s key
(⌃⌥0) > and the palette’s row says Show over the reference, and shows it`
failed web-build on main at 877df11: after ⌃⌥0 the Variables inspector wasn't
there within `waitFor`'s default 1 s (the test failed at 1019 ms). The next
commit's run passed the same test. The wait now allows 3 s, as other
`App.test.tsx` waits for slow panels do.
