## 2026-11-28, startup warning tests for kernel provider reservations (#996)

Follow-up from the review of PR #994 (#986, kernel provider name
reservation).

`kernel_providers::warn_bad_requirements` now returns the `Vec<String>` of
warning messages it logs via `tracing::warn!`, with the log text unchanged.
That lets unit tests assert both platform branches directly without
hooking a global tracing subscriber:

- `no_reservation_warnings_when_empty` (all platforms): an empty
  `[kernel_providers] reserve` map logs no warnings.
- `unparsable_requirements_warn_at_startup_on_macos`
  (`#[cfg(target_os = "macos")]`): valid requirements (`always`, `never`)
  produce no warnings; unparsable requirements produce one warning each
  naming the kernelspec and the parse failure, leaving valid entries
  quiet.
- `reserved_names_warn_at_startup_off_macos`
  (`#[cfg(not(target_os = "macos"))]`, run on Linux CI): a non-empty
  reservation map produces one warning stating that code signatures are
  checked on macOS only and naming the count of reserved names that stay
  refused.

Mutation check: skipping the warning push in `warn_bad_requirements` fails
`unparsable_requirements_warn_at_startup_on_macos` on macOS (and would fail
`reserved_names_warn_at_startup_off_macos` off macOS).
