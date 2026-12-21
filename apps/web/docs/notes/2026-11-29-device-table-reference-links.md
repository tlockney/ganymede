## 2026-11-29, link device table methods to the API reference (tlockney/ganymede#596)

Every method row in [`docs/device.md`](../device.md)'s generated support table
now links to its entry on the site's `device` reference
(`https://ganymede-server.com/docs/cell-api/device#<slug>`).

- `supportTable()` in `packages/device/src/support.ts` takes an optional
  `SupportTableOptions` (`{ link?: (method: string) => string | undefined }`),
  keeping existing no-argument callers unchanged and leaving notes and unlinked
  methods plain.
- `scripts/device-table.mjs` extracts VitePress heading slugs directly from the
  `` ### `device.<method>(...)` `` headings in `packages/device/docs/reference.md`
  (ignoring fenced code blocks) rather than guessing them from `SUPPORT`'s short
  call signatures, since headings carry the full TypeScript parameter names
  (such as `#device-location-reversegeocode-position-options` and
  `#device-output-result-options`). It fails if any `SUPPORT` method lacks a
  heading in `reference.md`.
- Links use the absolute `https://ganymede-server.com/docs/cell-api/device#<slug>`
  URL so they work both on GitHub (where relative links to
  `packages/device/docs/reference.md` would miss VitePress's heading slug format)
  and on the VitePress docs site (where `fetch-ganymede-ui.sh` copies
  `docs/device.md` into `docs/ganymede-ui/` and `config.mts` leaves absolute
  site URLs untouched).
- `scripts/device-table.test.mjs` verifies that `scripts/device-table.mjs`'s
  `slugify` agrees with `packages/device/scripts/reference.ts` on every heading
  and index link in `reference.md`, covers CRLF and tab-indented fence edge
  cases, and asserts that every method link emitted in `docs/device.md` targets
  a real heading anchor. When editing `packages/device/src/support.ts`, rebuild
  the workspace (`npm --workspace @tlockney/ganymede-device run build`) before
  running `node scripts/device-table.mjs --write`.
