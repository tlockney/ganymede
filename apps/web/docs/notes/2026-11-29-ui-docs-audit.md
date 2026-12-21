## 2026-11-29, post-v0.19.0 documentation audit (#989)

Audited `README.md`, `CONTRIBUTING.md`, `apple/README.md`, `docs/*.md`,
`docs/design/*.md`, and `packages/device/` against `origin/main` after
`v0.19.0` shipped, verifying each claim against source files:

- **`docs/apps.md`**: Updated "TypeScript in the in-app kernel" for
  `@tlockney/cdp-kernel` `0.17.0` package type fetching and IndexedDB
  caching (`cdp-kernel-types-v1`); fixed the Mac status bar section where
  it contradicted `ContentView.swift`/`InspectorController.showsNotebook`
  on connected-machine notebook tabs; added the missing `Device` tab to
  Mac Settings and missing sections to iPad/iPhone Settings; updated the
  `ganymede#973` Notebook Access note to name Ganymede v0.18.0+; clarified
  the tab strip's `+` menu vs `File > New Notebook`.
- **`README.md`**: Corrected Known gaps for saved widget state
  (`src/lib/widgets.ts` restores saved widget state without a kernel),
  added iPhone alongside Mac and iPad for terminals/text editor, and
  aligned the `saved output` meta-line wording with
  `src/lib/output-labels.ts`.
- **`docs/architecture.md`**, **`apple/README.md`**, **`CONTRIBUTING.md`**,
  and **`docs/releasing.md`**: Updated native settings, custom Mac tab
  strip (`Tabs/WorkspaceTabStore.swift`, `WorkspaceTabStrip.swift`),
  per-tab `PageModel`/`PageDocument`, `StatusBar`, `SharedConfig.swift`
  (`ganymede.toml`), `BackgroundServer` LaunchAgent, `MenuBarExtra`,
  `IPadPanel`, `ganymede#646` WebKit Worker decision, and Playwright WebKit
  / XCUITest suites (`e2e-webkit.yml`, `ui-tests.yml`).
- **`docs/device.md`**, **`docs/design/mac-visual-redesign/README.md`**,
  **`docs/design/connected-machines.md`**, and **`packages/device/`**:
  Updated device API summary, renamed the `From a machine's kernel`
  heading to `From a connected machine` so its anchor matches across both
  GitHub and VitePress (`#from-a-connected-machine`), and updated shipped
  `v0.19.0` redesign and connected-machines status tables, monorepo
  location (`ganymede-ui#560`), closed `#584` reference, and
  `ganymede#646` engine decision.
