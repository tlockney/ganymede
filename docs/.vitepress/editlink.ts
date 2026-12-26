// The "Edit this page on GitHub" link (themeConfig.editLink.pattern).
//
// VitePress serializes themeConfig functions into the client bundle with
// fn.toString() and rebuilds them with new Function(), so editLink must not
// reference anything outside itself: no module constants, imports or helpers,
// only string literals. docs/scripts/editlink.test.mjs runs it in that
// serialized form to catch a slip.
export function editLink({ filePath }: { filePath: string }): string {
  // The cell API pages are generated from doc comments
  // (docs/scripts/fetch-cell-api.mjs), so they link to those. The
  // exception is charts.md, which is hand-written in cdp-kernel's
  // docs/charts.md and edited there.
  // The pages under ganymede-ui/ are copies of apps/web/docs/
  // (docs/scripts/fetch-app-docs.sh).
  return filePath.startsWith("ganymede-ui/")
    ? `https://github.com/tlockney/ganymede/edit/main/apps/web/docs/${filePath.slice("ganymede-ui/".length)}`
    : filePath === "cell-api/charts.md"
      ? "https://github.com/tlockney/cdp-kernel/edit/main/docs/charts.md"
      : filePath === "cell-api/device.md"
        ? "https://github.com/tlockney/ganymede/blob/main/apps/web/packages/device/src/device.ts"
        : filePath.startsWith("cell-api/")
          ? "https://github.com/tlockney/cdp-kernel/tree/main/runtime"
          : `https://github.com/tlockney/ganymede/edit/main/docs/${filePath}`;
}
