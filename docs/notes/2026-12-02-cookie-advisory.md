## 2026-12-02, cookie 0.18.3 for GHSA-8wcq-xq25-7fhm (#1073)

The Dependabot sweep moved `cookie` from 0.18.2 to 0.18.3 in `Cargo.lock` for GHSA-8wcq-xq25-7fhm: private cookie nonces can repeat in a process that forks. `cookie` comes in through `ureq` (its cookies feature, via `cookie_store`) in `ganymede-cli`. Ganymede doesn't use private cookies and the lockfile has no `aes-gcm`, so the path wasn't reachable, but the fix is a patch release in range, so taking it was cheaper than recording why not.

Dependabot raised the alert before RustSec published an advisory, so the `audit` job on main was still green. Taking the fix now keeps that job from turning red on an unrelated PR later.
