## 2026-11-28, Refresh README screenshots for visual redesign (#844)

Refreshed the README screenshots (`screenshots/{notebook,browser-kernel}-{light,dark}.png`) for Step 8 of #844 so they reflect `main` (recessed code/output cards, Run Cell orange pill, Notebook/Journal toggle, status line, and unified Find sidebar) rather than pre-redesign v0.17.1:

- Updated `e2e/screenshots.spec.ts` to capture `Orbits.ipynb` at `1280x920` after `waitForIdle` so the kernel status is settled and all four cells (including the `TypeError` cell and stack trace) appear in `notebook-{light,dark}.png`.
- Regenerated and visually checked `screenshots/{notebook,browser-kernel}-{light,dark}.png` via Playwright (`e2e/screenshots.spec.ts`, `e2e/browser-kernel.spec.ts`).
- Added an `**Unreleased.**` note under the README screenshots while v0.17.1 remains the latest tagged release, and updated the Shell palette summary.
