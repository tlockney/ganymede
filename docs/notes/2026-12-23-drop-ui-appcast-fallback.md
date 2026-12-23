## 2026-12-23, dropping the ganymede-ui appcast fallback (#1197)

v0.24.0 is the first release here with the Mac app and its `appcast.xml`,
so `apple-main-build.yml` reads the base build number from this
repository's latest release only, and fails on any status but 200. The
base is 501, so main builds (`501.N`) sort above the earlier `47.N` and
ganymede-ui's `46.N`. The landing page's Mac download button no longer
falls back to ganymede-ui's latest release either.
