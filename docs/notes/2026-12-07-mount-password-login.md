## 2026-12-07, Machine mount: password login and stock jupyter_server test (#1094)

Part of ganymede-ui#706. A machine under `/machines/{id}/` could only be
mounted by token (or none). A stock `jupyter_server` with a password has no
token a program can use, so the mount now logs in itself.

Where things are:

- `ganymede-gateway/src/mount.rs`: `Machine`'s `token` field became a
  `Credential` (`None`, `Token`, `Password`), and `Machines::add_with_password`
  adds the third. An empty password is an error; an empty token is still none.
  Neither the password nor the cookies have a `Debug`.
- Login: `GET login` for `_xsrf`, then `POST login` with
  `password=...&_xsrf=...` form-encoded by hand (reqwest has no `form`
  feature here, to avoid adding a reqwest feature) and `Cookie: _xsrf`.
  A 3xx that sets a cookie besides `_xsrf` is success; 200, 401 or 403 is a
  refusal. Every `Set-Cookie` of both responses goes into a small jar
  (name and value; `Max-Age` and `Expires` deletions honored; the other
  attributes ignored).
- Sending: each forwarded request and websocket gets `Cookie` and
  `X-XSRFToken`, and no `Authorization`. The first request logs in (not
  `add`), under a `tokio::sync::Mutex` so requests that arrive together
  share one login. The wait and the login end when the machine is removed or
  replaced (the same `closed` watch).
- Expiry: 401, 403, or a redirect to `{base}login` makes the request log in
  again and go out once more, if the session it used is still the current
  one (a generation counter), else it just uses the newer session. A
  websocket handshake refused with 401 or 403 does the same. A second
  failure is the page's.
- No login storm: a refused login is not tried again for 10 s
  (`LOGIN_RETRY_DELAY`; `Machines::with_login_retry_delay` is for tests). In
  that time a request with no session gets a 502 with the refusal, and one
  whose second login was refused gets the machine's own first answer.
- A deliberate addition: a session counts as ended only after the machine
  has accepted it once, or when it never has and is older than the retry
  delay. A login that never works (a 403 right after it) would otherwise
  log in again on every forbidden request; a fresh one is not replaced, an
  old one is, once.
- Re-logins are rate limited: one login made because a response was turned
  down (401, 403, redirect to `login`, or a websocket handshake 401 or 403)
  happens at most once per retry delay per machine (`last_relogin`). Inside
  the window the request gets the machine's own answer and no login is made.
  A path that answers 403 to every session therefore costs one login per
  10 s, not one per request. A request is still retried at most once.
- The refusal stamp is not cleared on a successful login (it was dead: a
  login is only made once the stamp has aged out).
- FFI: `ganymede_server_add_machine_password` in `ganymede.h`, `smoke.c`
  and `tests/server.rs`. The server crate's no-`gateway` stub has it too.
  There is no symbol list or ABI check to update; `scripts/ffi-smoke.sh`
  links the header against the library.

Tests:

- `ganymede-gateway/tests/mount.rs`: a stand-in with jupyter_server's login
  (`_xsrf`, form check, 302 with a session cookie): first-request login, the
  page's cookie and `X-XSRFToken` never forwarded, no `Set-Cookie` to the
  page, 403/401/redirect expiry, a redirect elsewhere, a login that never
  worked (and one older than the delay, replaced once), the re-login rate
  limit, a login page that is a 404 or 500, a 302 without a session cookie,
  a redirect to `login` on another host or port, websocket handshakes (a
  never-accepted session, a 404 on a good one), replacing the machine while
  the retry's login hangs, a wrong password (one login, then 502 without more), a retry after
  the delay, a refused second login, eight concurrent requests and one
  login, replacing the machine during a login, and a websocket that logs in
  again. Unit tests cover the jar, HTTP dates and form encoding.
- `ganymede-gateway/tests/stock_jupyter.rs`: the real `jupyter server`
  (found as the CLI e2e tests find it; `GANYMEDE_E2E_REQUIRE_JUPYTER=1` makes
  a missing one fail) by token, by password and by token under
  `/user/alice/`: `api/status`, a notebook PUT and GET, `files/`, a
  python3 kernel run over `channels` (skipped without a `python3`
  kernelspec unless `GANYMEDE_E2E_KERNELS` lists it), a terminal opened
  and closed with `api/terminals`, and the 404s of `api/collaboration` and
  `api/metrics/v1/kernel_usage` (checked to be jupyter_server's own page);
  also by password under `/user/alice/`, and a wrong password. It runs in `cargo test --workspace`, so the e2e and coverage
  jobs, which install `jupyter_server`, run it.

Not done: JupyterHub's own OAuth login (a Hub API token works with the
single-user server's `/user/<name>/` URL), and the app's side (ganymede-ui#706:
the Keychain, a password field).
