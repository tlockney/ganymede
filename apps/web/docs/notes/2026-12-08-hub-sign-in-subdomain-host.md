## 2026-12-08, JupyterHub sign-in docs: subdomain_host Hubs and timed-out tokens (#1285)

Follow-ups from the review of #1284 (JupyterHub sign-in, #1271), docs only.

- **Hubs with `subdomain_host`.** Such a Hub serves each user's server on
  its own host. The app looks for the Token page only on the server URL's
  origin (`HubServer.isTokenPage` through `isOnHub`), so when the Hub sends
  sign-in or its Token page to another host, the sheet doesn't recognise it
  and starts no timer (the 30-second timer runs only while a token is being
  made). What a real Hub does with `/hub/token` on a user's host (redirect
  to the Hub's host, an error, or serve it) is unchecked, so
  `docs/apps-machines.md` says to paste a token on such a Hub and hedges
  what the sheet shows. The check against a Hub with `subdomain_host` is a
  line on ganymede-ui#1199. Failing with that text when a Hub page finishes
  loading on another host waits on that check.
- **Timed-out token.** Added to the list of cases where an unsaved token
  stays on the Hub: the request can still make a token after the 30-second
  timeout, and **Try Again** makes another.

The JupyterHub section's Unreleased note already covers the section, so no
new note. Nothing here changes code, so no tests.
