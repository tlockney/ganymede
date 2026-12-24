## 2026-12-23, test that bundle URLs use the lockfile (#1247)

A new test loads `virtual:kernel-modules` from the `kernelModules()` plugin and checks that each bundle's URL is named by the text of `package-lock.json`. Nothing failed before if the plugin stopped passing it, and a web view could then keep a stale bundle.
