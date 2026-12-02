## 2026-12-01, Mac toolbar save-state note wording (#1057)

Review follow-ups from #1054 (#1030), docs only:

- [`docs/apps.md`](../apps.md): the Mac toolbar's **Unreleased.** note now lists everything #1054 added there, as the iPad and iPhone notes do: red warning emphasis for save warnings in the toolbar's save note (locked included: v0.19.0 drew every save note grey), and warning details and **Retry Save** in the kernel popover. The popover's save state line and **Review Recovery Copies…** are left out: v0.19.0's kernel popover already has both (`NativeChrome.swift` `saveNoteStyle` and `KernelPopover`, from `HeaderStatus.saveNeedsAttention`, `saveDetail` and `saveMenuAction`). #1054 is not in v0.19.0, so the note stays.
- [`2026-11-29-native-header-save-states.md`](2026-11-29-native-header-save-states.md): the docs line now names `README.md`, which #1054 also updated.

Checked with `npm run check`.
