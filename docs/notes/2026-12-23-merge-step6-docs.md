## 2026-12-23, the docs site reads the apps' docs from this tree (#1251)

Step 6 of the repository merge. The site's fetch scripts no longer clone
ganymede-ui: the apps' pages come from `apps/web/docs/`, the device reference
from `apps/web/packages/device`, and the example notebooks from
`apps/web/examples/`. `pages.yml` rebuilds when those change, and the
`ganymede-ui-docs` dispatch is gone.

- The pages keep their `/docs/ganymede-ui/` URLs, so published links work.
  `/docs/ganymede-ui/releasing` is the exception: that page did not move
  here, and [Releasing](../releasing.md) replaces it.
- With the sources in this tree, a dead link to an apps or example page now
  fails the build when the pages were fetched. It used to warn, since
  another repository could rename them.
- `apps/web/CLAUDE.md` now defers to the root `CLAUDE.md`.
- Links to ganymede-ui's source, issues and security form point here, as
  do the in-app device reference's links and the packages' `repository`
  fields.
