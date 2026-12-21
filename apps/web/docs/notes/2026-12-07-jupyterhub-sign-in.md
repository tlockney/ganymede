## 2026-12-07, JupyterHub sign-in (#1271)

A remote whose URL is a JupyterHub single-user server
(`https://hub.example/user/<name>/`, under a prefix, or a named server
`.../user/<name>/<server>/`) gets a **Sign in with JupyterHub…** button in
Edit Remote. It opens the Hub's own sign-in in an in-app web view. Once the
person is signed in, the app asks the Hub for a new API token scoped to that
one server and puts it in the Token field; Save keeps it in the keychain as
for any token remote. No token copying.

**Why a minted token, not an OAuth session in the server.** A Hub OAuth
session would live in the Rust server, and kernels, terminals, the probe and
the mount would each need to learn it. A regular Hub API token makes the
remote an ordinary token remote, so all of those work unchanged and no
Ganymede (Rust) change is needed.

**Scope.** `access:servers!server=<urluser>/<servername>` (empty server name
for the default server): the token reaches that one server, not the user's
account. Verified against a real Hub: such a token gets 200 on
`/user/alice/api/status`, `/api/kernels`, `/api/kernelspecs` and 403 on the
Hub's token APIs. No `expires_in` is sent, so the Hub applies its own maximum
if it has one. The token's note is `Ganymede on <device name>` (the Mac's computer name
from `SCDynamicStoreCopyComputerName`, not `Host.current()`, which can block
on name resolution; "iPad" or "iPhone" on iOS, which gives no user-assigned
name without an entitlement), to find and revoke it on the Hub's Token page.
A Hub before JupyterHub 3.0 (where `scopes` came to the token API) ignores
`scopes` and makes a full-account token: the script sees that the answer
doesn't list the scope, deletes the token and says so, and the person pastes a
token instead. If the delete fails (an error status, or `fetch` throws), the
message names the token to revoke by hand (`Ganymede on <device>`).

**Flow.** The web view loads `<prefix>hub/token`; signed out, the Hub
redirects to its login and back. When the main frame finishes loading exactly
that page (same scheme, host and port), `mintScript` runs there through
`callAsyncJavaScript` in `.defaultClient` (an isolated world), with `prefix`,
`note` and `scope` as arguments. It reads `_xsrf` (no header on an older Hub
without it), asks `hub/api/user` who is signed in (an admin may open another
user's server), and POSTs `hub/api/users/<name>/tokens`. The web view uses a
non-persistent data store, so no Hub cookie outlives the sheet; popups load in
the same view (OAuth providers open them). At most one mint per load; Cancel
during a mint drops the result (a token may remain on the Hub: revoke it
there).

**Validated.** The mint script was run against a real JupyterHub 6.2.0 in a
headless Chromium: form login, scope `access:servers!server=<user>/`; the
token reaches `/user/<name>/api/status` and `/api/kernels`, and a scope for
another user's server is refused with 400. A POST for the wrong user answers
403 with a `message`. Also expected fine on 3.0+. WebKit runs the script only
in the by-hand check below. A Hub that signs in through Google may refuse the
embedded page; follow-up in #1283.

**Timeout.** A mint that hasn't finished 30 seconds after it starts fails with
"The Hub didn't answer. Try Again, or paste a token."; a late answer of that
mint is dropped.

**Which step failed.** The script's Hub error answers carry `step`: `user` for
`GET hub/api/user`, `token` for the POST. A 403 on `token` says the Hub
refused a token for this server; a 401 or 403 on `user` says "The Hub didn't
accept this sign-in. Try Again." (the session isn't one the Hub accepts, not a
refusal to make tokens). The take-back failures keep status 0.

**Address line.** The sheet shows the scheme and host of the page now showing,
updated on `didCommit` (`HubServer.addressLine(for:)`), such as `https ·
github.com` on an OAuth provider's page: the person sees whose page they are
typing a password into.

**Plain http.** App Transport Security lets the apps load plain http only from
local addresses, so a web view load of `http://name.ts.net:8000/...` fails with
`NSURLErrorAppTransportSecurityRequiresSecureConnection`. The sheet then says
the app opens only https Hubs, or local addresses, to sign in, and to paste a
token (`HubSignInState.loadFailed`).

**Error answers.** A main-frame error answer (400 or more) for the Hub's token
page still shows (the Hub's own error page), and the sheet says "The Hub
answered <status> for <path>. Is the URL the server's /user/<name>/ address?"
(`HubSignInState.responseFailed`; ignored when closed or minting). The message
stays until Try Again, so the error page finishing loading doesn't replace it
or start a mint. Errors on other Hub pages don't stop the sign-in:
JupyterHub's login form answers 403 to a wrong password and shows the form
again (`HubServer.stopsSignIn`).

**Tests.** 67c7ea6 built and passed on a Mac: macOS `GanymedeTests` 1727
passed; iOS `Ganymede-iOS` on iPad Pro 11-inch 1295 passed, 8 skipped; no
warnings in the changed files. The decisions (which page
starts a mint, late results, retry, timeout) are in
the pure `HubSignInState`, and `HubServer.parse`, `isTokenPage`, `scope`,
`note`, `isOnHub`, `signInTarget`, the caption predicate and
`HubTokenResult.from` are pure too: all have tests in `HubSignInTests`, and
every guard in `HubSignInState` has a test that fails without it. The
minting script itself runs in JavaScriptCore against a stub `fetch` (success,
the signed-in user's name, no `_xsrf` cookie, a refusal, the user lookup
failing, the take-back and its failure, `fetch` throwing). The web view is
plumbing only, checked by hand.

**By hand, Mac (#1205).** Needs a real Hub and a person.

- Edit a remote with a form-login Hub URL, **Sign in with JupyterHub…**: the
  token fills in, the caption shows, **Check Server** runs; Save, then kernels
  and a terminal work.
- A Hub that signs in with GitHub OAuth: the popup loads in the sheet and the
  token is made.
- The token's note on the Hub's Token page reads `Ganymede on <computer name>`.

**By hand, iPad and iPhone (#1206).**

- The same sign-in in the sheet: the keyboard doesn't hide the Hub's page or
  the Cancel button on iPad. Save, then kernels and a terminal work.
- The note reads `Ganymede on iPad` (or `iPhone`).

A Hub that signs in through Google may refuse the in-app page: paste a token
then (said in apps-machines.md, #1283).

**Checked only by hand.** The WebKit run of the script
(`callAsyncJavaScript` in `.defaultClient` with WebKit's cookies, `_xsrf`
included) is covered by the by-hand lists above, not by a test. Hubs with
`subdomain_host` (each user's server on its own host) are unchecked: the
token page and the server are on different origins there.

**UI-test candidates for ui#920.** The button shows for a `/user/<name>/`
URL; it is hidden under Password and with an SSH tunnel; the sheet shows the
host (`hub-sign-in-host`); Cancel closes the sheet (`hub-sign-in-cancel`).
