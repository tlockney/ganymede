## 2026-12-15, Reference Insert in a second iPad window says it isn't available (#1211)

The last item of #1211. Thomas dropped Insert from a second iPad scene's
reference sheet on 2026-12-14: that sheet only opens from the Terminal and
Editor windows, which have no notebooks, so Insert stays disabled there.
The disabled reason read "Insert isn't available here yet", and
`docs/apps-ipad-iphone.md` said "for now (#1211)", both promising a change
that won't come. `APIReferenceWebCoordinator.insertUnavailableReason` is
now "Insert isn't available here", the test that pins it
(`APIReferenceTests`) follows, and the docs say why the sheet has no target.

The other items of #1211 merged in PRs 1346, 1368, 1369, 1370, 1371 and 1376.
