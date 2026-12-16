## 2026-12-15, Sign in with JupyterHub: Google refuses web views (#1283)

Decision on the issue: detect and explain, don't switch to
`ASWebAuthenticationSession` (it can't read the Hub's cookies) and don't
change the user agent (against Google's policy).

- `HubServer.isGoogleSignIn(_:)`: https, host `accounts.google.com` or a
  subdomain, port none or 443; near-miss hosts don't match.
- `HubSignInState.navigationAllowed(to:isMainFrame:)` cancels a main-frame
  navigation to it and sets the new `.googleRefused` phase; subframes are
  allowed. A mint in flight is superseded, so a late token is deleted; no
  mint starts afterwards (`pageFinished`), and Cancel sweeps only if a mint
  had started.
- `HubSignInController` implements `decidePolicyFor navigationAction` (also
  seen on redirects), so the Google page never loads. `HubSignInView` shows
  the message, **Open Token Page** (`openURL`) and **Paste a Token**, which
  closes the sheet to the remote's own token field (no second field).
- Swift can't build in the container; reviewed by reading. A macOS-only
  controller test (`testControllerCancelsAScriptNavigationToGoogle`) drives a
  real `WKWebView` whose page script navigates to Google and waits for
  `.googleRefused`: it covers the `decidePolicyFor` wiring (the navigation is
  cancelled, so nothing contacts Google).
