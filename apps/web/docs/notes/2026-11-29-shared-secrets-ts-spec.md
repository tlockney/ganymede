## 2026-11-29, shared named secrets TypeScript and protocol spec (#570)

Implemented PR 1 of the shared named secrets design
([packages/device/docs/secrets.md](../../packages/device/docs/secrets.md)),
updating the TypeScript API validation, TSDoc, support matrix, tests,
generated reference, and protocol specification without touching the Swift
bridge (PRs 2 and 3):

- **`packages/device/src/device.ts`**: Tightened `checkSecretName` from
  1–128 UTF-16 code units without NUL/lone surrogates to 1–64 ASCII
  characters matching `/^[A-Za-z0-9._-]{1,64}$/` so shared secret names
  shown in permission prompts cannot spoof lookalikes or carry control
  characters, while forwarding caller casing on the wire so the host can
  preserve the first spelling in `kSecAttrLabel`. Updated TSDoc on
  `Secrets`, its four methods, and `Device.secrets` for case-insensitive
  ASCII lookup, separate per-name read (`secrets:<name>`) and replace
  (`secrets.set:<name>`) grants, replace-only `set`, never-kept `delete`
  (`secrets.delete:<name>`), read-grant-scoped `list`, and headless
  semantics.
- **`packages/device/src/support.ts`** & **`packages/device/scripts/reference.ts`**:
  Updated the `secrets.*` support notes and the `Secrets` reference
  section intro. Left `headless` unset on `secrets.delete` (documenting
  its headless `denied` behavior in the note instead) because
  `test/swift.test.ts` checks `headless: "no"` strictly against Swift's
  dialog and foreground methods (which reject `unavailable` headless),
  whereas `secrets.delete` fails `denied` simply because its ledger grant
  is never kept.
- **`packages/device/docs/protocol.md`**: Rewrote `## Secrets` from
  `secrets.md`, covering the per-name ledger capabilities, replace-only
  `set`, never-kept `delete`, read-scoped `list`, Keychain layout and App
  Group index keys, headless rules, and error codes.
- **`packages/device/test/secrets.test.ts`**: Expanded unit tests for
  1-char and 64-char valid names, casing preservation on the wire,
  rejection of empty, 65-char, whitespace, control, emoji, Cyrillic
  lookalike, punctuation, lone-surrogate, and non-string names across
  `get`, `set`, and `delete`, 64 KiB UTF-8 value bounds, host error
  propagation, malformed replies, and the permission trio.
- **Generated docs**: Rebuilt `@tlockney/ganymede-device`, regenerated
  [packages/device/docs/reference.md](../../packages/device/docs/reference.md)
  and the method table in [docs/device.md](../device.md), and updated the
  note above `docs/device.md`'s table so it no longer says the rows
  describe the old per-notebook store.
