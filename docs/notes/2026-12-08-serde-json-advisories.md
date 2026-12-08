## 2026-12-08, serde_json advisories (#1105)

RUSTSEC-2026-0649 and RUSTSEC-2026-0650 landed against `serde_json`
1.0.154 and turned main's `audit` job red. Both are fixed in 1.0.157, a
lockfile-only update (`cargo update -p serde_json`).

Ganymede's code never names `RawValue`, so it is easy to read these as
unreachable. They aren't: axum enables serde_json's `raw_value` feature,
and features are unified across the build, so every `Value` the server
parses from a client honours the `$serde_json::private::RawValue` token.
`cargo tree -e features -i serde_json --workspace` shows who turns a
feature on; check it before calling a serde_json advisory unreachable.
